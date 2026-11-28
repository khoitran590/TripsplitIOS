import SwiftUI
import Observation
import Security
import os
import AuthenticationServices
import CryptoKit

// MARK: - Supabase configuration

enum BackendTransportPolicy: Sendable {
    case httpsOnly
    case loopbackHTTP
}

struct BackendNetworkPolicy: Sendable {
    let requestTimeout: TimeInterval
    let resourceTimeout: TimeInterval
    let waitsForConnectivity: Bool
}

struct BackendConfiguration: Sendable {
    let url: String
    let publicKey: String
    let transportPolicy: BackendTransportPolicy
    let includesDetailedDiagnostics: Bool
    let networkPolicy: BackendNetworkPolicy
}

/// The one build-time boundary between local development and the hosted backend.
/// Both client keys are public identifiers; privileged service/provider secrets must
/// remain in Supabase Edge Function configuration and never enter the app bundle.
enum BackendEnvironment {
    nonisolated static let localDevelopment = BackendConfiguration(
        url: "http://127.0.0.1:54321",
        publicKey: "sb_publishable_ACJWlzQHlZjBrEguHvfOxg_3BJgxAaH",
        transportPolicy: .loopbackHTTP,
        includesDetailedDiagnostics: true,
        // A stopped/restarting local stack should behave like an immediate development
        // outage, not leave sign-in and startup sync waiting for a production-sized retry.
        networkPolicy: BackendNetworkPolicy(
            requestTimeout: 5,
            resourceTimeout: 5,
            waitsForConnectivity: false
        )
    )

    nonisolated static let production = BackendConfiguration(
        url: "https://ttgwzwvlochpvtxrxkoz.supabase.co",
        publicKey: "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InR0Z3d6d3Zsb2NocHZ0eHJ4a296Iiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODIyNTUxMzksImV4cCI6MjA5NzgzMTEzOX0.IfrhBTPNEozGUHJb2J_IH2E5RABFK4PlQihZAOx79f4",
        transportPolicy: .httpsOnly,
        includesDetailedDiagnostics: false,
        networkPolicy: BackendNetworkPolicy(
            requestTimeout: 20,
            resourceTimeout: 60,
            waitsForConnectivity: true
        )
    )

    #if DEBUG
    #if LOCAL_SUPABASE || LOCAL_SUPABASE_INTEGRATION || LOCAL_SUPABASE_OUTAGE
    // Local Supabase is intentionally opt-in. Making every Debug build use loopback
    // breaks ordinary sign-in whenever Docker is stopped and can never work on a
    // physical iPhone, where 127.0.0.1 is the phone rather than the development Mac.
    nonisolated static let current = localDevelopment
    #else
    nonisolated static let current = production
    #endif
    #else
    nonisolated static let current = production
    #endif
}

/// The configured Supabase connection used by existing service clients.
enum SupabaseConfig {
    nonisolated static let url = BackendEnvironment.current.url
    /// Kept as `anonKey` for compatibility with existing call sites. Supabase accepts
    /// both legacy anon JWTs and current publishable keys in the `apikey` header.
    nonisolated static let anonKey = BackendEnvironment.current.publicKey

    nonisolated static var isConfigured: Bool {
        !url.contains("YOUR-PROJECT-REF") && !anonKey.contains("YOUR-SUPABASE-ANON-KEY")
    }

    /// Sign in with Apple requires a paid Apple Developer Program team (personal teams
    /// can't sign the `com.apple.developer.applesignin` entitlement). Flip to true after
    /// enrolling AND re-adding `CODE_SIGN_ENTITLEMENTS = Tripsplit/Tripsplit.entitlements`
    /// to both target configurations in project.pbxproj — the code path is otherwise ready.
    nonisolated static let appleSignInEnabled = false
}

// MARK: - Auth models

/// Describes the manner in which the current session was authenticated,
/// allowing coordinators (such as onboarding) to differentiate between brand
/// new user registrations, returning logins, and cold session restores.
enum AuthIntent: Equatable, Sendable {
    /// A brand new user account was registered on this device.
    case newRegistration
    /// An existing user actively signed into their account on this device.
    case existingSignIn
    /// An existing session was restored from Keychain at launch (silent, non-blocking).
    case sessionRestored
}

/// A simple typed auth error whose message is safe to show to the user.
struct AuthError: Error, LocalizedError {
    let message: String
    var statusCode: Int?
    var errorDescription: String? { message }

    init(message: String, statusCode: Int? = nil) {
        self.message = message
        self.statusCode = statusCode
    }
}

// MARK: - Backend security helpers

enum BackendSecurity {
    nonisolated static let logger = Logger(subsystem: "com.tripsplit.app", category: "backend")

    /// Builds the hardened session configuration shared by backend clients. Tests use
    /// this seam to verify that local outages fail quickly without weakening Release.
    nonisolated static func sessionConfiguration(
        for backend: BackendConfiguration = BackendEnvironment.current,
        requestTimeout: TimeInterval? = nil,
        resourceTimeout: TimeInterval? = nil
    ) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout ?? backend.networkPolicy.requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout ?? backend.networkPolicy.resourceTimeout
        configuration.waitsForConnectivity = backend.networkPolicy.waitsForConnectivity
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// Creates a credential-preserving session. Long-running, user-initiated AI calls
    /// can override only their timeouts while retaining the environment's connectivity
    /// and redirect security policies.
    nonisolated static func makeSecureSession(
        for backend: BackendConfiguration = BackendEnvironment.current,
        requestTimeout: TimeInterval? = nil,
        resourceTimeout: TimeInterval? = nil
    ) -> URLSession {
        URLSession(
            configuration: sessionConfiguration(
                for: backend,
                requestTimeout: requestTimeout,
                resourceTimeout: resourceTimeout
            ),
            delegate: RedirectAuthPreserver(),
            delegateQueue: nil
        )
    }

    /// One shared session for every backend call. A `let` (not a computed property) so
    /// TLS connections and HTTP/2 streams are reused across requests — building a fresh
    /// URLSession per call forces a new handshake every time and makes each tap-triggered
    /// save/upload noticeably slower.
    nonisolated static let secureSession = makeSecureSession()

    nonisolated static func normalizedEmail(_ email: String) -> String {
        email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    nonisolated static func isValidEmail(_ email: String) -> Bool {
        let trimmed = normalizedEmail(email)
        guard trimmed.count <= 254 else { return false }
        let pattern = #"^[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}$"#
        return trimmed.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    nonisolated static func isStrongPassword(_ password: String) -> Bool {
        password.count >= 8 && password.count <= 256
    }

    nonisolated static func isSafeStoragePath(_ path: String) -> Bool {
        guard path.count <= 180, !path.hasPrefix("/"), !path.contains("..") else { return false }
        return path.range(of: #"^[a-f0-9-]+/[A-Za-z0-9._-]+\.(jpg|jpeg)$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Authenticated requests and redirects must stay on the exact configured origin.
    /// Production accepts HTTPS only. Local HTTP is a narrowly scoped Debug policy whose
    /// configured and requested hosts must both be loopback addresses.
    nonisolated static func isTrustedBackendURL(
        _ url: URL?,
        configuration: BackendConfiguration = BackendEnvironment.current
    ) -> Bool {
        guard let url,
              let expected = URL(string: configuration.url),
              let scheme = url.scheme?.lowercased(),
              let expectedScheme = expected.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              let expectedHost = expected.host?.lowercased(),
              scheme == expectedScheme,
              host == expectedHost,
              url.user == nil,
              url.password == nil else {
            return false
        }

        switch configuration.transportPolicy {
        case .httpsOnly:
            guard expectedScheme == "https" else { return false }
        case .loopbackHTTP:
            guard expectedScheme == "http",
                  isLoopbackHost(expectedHost),
                  isLoopbackHost(host) else { return false }
        }

        return effectivePort(for: url) == effectivePort(for: expected)
    }

    nonisolated private static func isLoopbackHost(_ host: String) -> Bool {
        host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    nonisolated private static func effectivePort(for url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    nonisolated static func log(_ message: String, statusCode: Int? = nil, error: Error? = nil) {
        if BackendEnvironment.current.includesDetailedDiagnostics {
            if let statusCode {
                logger.error("\(message, privacy: .public) status=\(statusCode, privacy: .public)")
            } else if let error {
                logger.error("\(message, privacy: .public) error=\(String(describing: error), privacy: .private)")
            } else {
                logger.error("\(message, privacy: .public)")
            }
        } else if let statusCode {
            logger.error("Backend request failed status=\(statusCode, privacy: .public)")
        } else {
            logger.error("Backend request failed")
        }
    }
}

/// Preserves credentials only for a tightly bounded same-origin Supabase redirect.
/// Redirect destinations are untrusted input: forwarding a bearer token to a different
/// scheme, host, or port would hand the user's session to that server.
final class RedirectAuthPreserver: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    nonisolated static let maximumRedirectCount = 5

    private let lock = NSLock()
    private var redirectCounts: [Int: Int] = [:]

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard BackendSecurity.isTrustedBackendURL(response.url),
              BackendSecurity.isTrustedBackendURL(request.url),
              claimRedirect(for: task.taskIdentifier) else {
            clearRedirects(for: task.taskIdentifier)
            BackendSecurity.log("Blocked an untrusted or excessive backend redirect", statusCode: response.statusCode)
            completionHandler(nil)
            return
        }

        var updated = request
        if let original = task.currentRequest ?? task.originalRequest {
            for header in ["Authorization", "apikey"] where updated.value(forHTTPHeaderField: header) == nil {
                updated.setValue(original.value(forHTTPHeaderField: header), forHTTPHeaderField: header)
            }
        }
        // Do not log Location: signed URLs and invitation tokens may live in a query.
        BackendSecurity.log("Followed a trusted backend redirect", statusCode: response.statusCode)
        completionHandler(updated)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        clearRedirects(for: task.taskIdentifier)
    }

    private func claimRedirect(for taskIdentifier: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let next = (redirectCounts[taskIdentifier] ?? 0) + 1
        redirectCounts[taskIdentifier] = next
        return next <= Self.maximumRedirectCount
    }

    private func clearRedirects(for taskIdentifier: Int) {
        lock.lock()
        redirectCounts[taskIdentifier] = nil
        lock.unlock()
    }
}

/// The persisted result of a successful sign-in.
struct AuthSession: Codable, Equatable {
    var accessToken: String
    var refreshToken: String
    var email: String?
}

// MARK: - Auth service (Supabase GoTrue REST API)

/// Talks to Supabase Auth (`/auth/v1`) directly over URLSession — no SDK required.
actor AuthService {
    static let shared = AuthService()
    private let session = BackendSecurity.secureSession

    private struct TokenResponse: Decodable {
        let accessToken: String?
        let refreshToken: String?
        let user: AuthUser?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case user
        }
    }

    private struct AuthUser: Decodable {
        let id: String?
        let email: String?
    }

    /// GoTrue error payloads vary by version; this decodes all the common shapes.
    private struct GoTrueError: Decodable {
        let error: String?
        let errorDescription: String?
        let msg: String?
        let message: String?

        enum CodingKeys: String, CodingKey {
            case error
            case errorDescription = "error_description"
            case msg, message
        }

        var text: String {
            errorDescription ?? message ?? msg ?? error ?? "Something went wrong."
        }
    }

    enum SignUpOutcome {
        case signedIn(AuthSession)
        case needsConfirmation
    }

    func signIn(email: String, password: String) async throws -> AuthSession {
        let email = try validateCredentials(email: email, password: password)
        let data = try await post("/auth/v1/token?grant_type=password", body: ["email": email, "password": password])
        let token = try JSONDecoder().decode(TokenResponse.self, from: data)
        guard let access = token.accessToken, let refresh = token.refreshToken else {
            throw AuthError(message: "Unexpected response from the server.")
        }
        return AuthSession(accessToken: access, refreshToken: refresh, email: token.user?.email ?? email)
    }

    func signUp(email: String, password: String) async throws -> SignUpOutcome {
        let email = try validateCredentials(email: email, password: password)
        guard BackendSecurity.isStrongPassword(password) else {
            throw AuthError(message: "Use a password with at least 8 characters.")
        }
        let data = try await post("/auth/v1/signup", body: ["email": email, "password": password])
        let token = try? JSONDecoder().decode(TokenResponse.self, from: data)
        if let access = token?.accessToken, let refresh = token?.refreshToken {
            return .signedIn(AuthSession(accessToken: access, refreshToken: refresh, email: token?.user?.email ?? email))
        }
        // No session returned → the project requires email confirmation.
        return .needsConfirmation
    }

    func resetPassword(email: String) async throws {
        let email = try validateEmail(email)
        _ = try await send("POST", "/auth/v1/recover", body: ["email": email])
    }

    func resendConfirmation(email: String) async throws {
        let email = try validateEmail(email)
        _ = try await send("POST", "/auth/v1/resend", body: ["type": "signup", "email": email])
    }

    /// Exchanges an Apple identity token for a Supabase session (GoTrue's `id_token`
    /// grant). `nonce` is the raw nonce whose SHA-256 hash was sent in the Apple
    /// request; GoTrue verifies it against the token's `nonce` claim.
    func signInWithApple(identityToken: String, nonce: String) async throws -> AuthSession {
        let data = try await post(
            "/auth/v1/token?grant_type=id_token",
            body: ["provider": "apple", "id_token": identityToken, "nonce": nonce]
        )
        let token = try JSONDecoder().decode(TokenResponse.self, from: data)
        guard let access = token.accessToken, let refresh = token.refreshToken else {
            throw AuthError(message: "Unexpected response from the server.")
        }
        return AuthSession(accessToken: access, refreshToken: refresh, email: token.user?.email)
    }

    /// Whether `accessToken` is currently accepted as a signed-in user by Supabase Auth.
    /// Used to diagnose sync failures: a false result means the session isn't reaching the
    /// backend as an authenticated user (expired, or the `Authorization` header stripped in
    /// transit), which is the real cause behind an RLS "row violates policy" (anon) rejection.
    func isSessionAccepted(accessToken: String) async -> Bool {
        guard SupabaseConfig.isConfigured, let url = URL(string: SupabaseConfig.url + "/auth/v1/user") else {
            return false
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    func refreshSession(refreshToken: String, email: String?) async throws -> AuthSession {
        let data = try await post("/auth/v1/token?grant_type=refresh_token", body: ["refresh_token": refreshToken])
        let token = try JSONDecoder().decode(TokenResponse.self, from: data)
        guard let access = token.accessToken, let refresh = token.refreshToken else {
            throw AuthError(message: "Unexpected response from the server.")
        }
        return AuthSession(accessToken: access, refreshToken: refresh, email: token.user?.email ?? email)
    }

    /// Updates the signed-in user's password. Requires the user's own access token
    /// (the anon key is not sufficient for this endpoint).
    func updatePassword(accessToken: String, newPassword: String) async throws {
        guard BackendSecurity.isStrongPassword(newPassword) else {
            throw AuthError(message: "Use a password with at least 8 characters.")
        }
        _ = try await send("PUT", "/auth/v1/user", body: ["password": newPassword], accessToken: accessToken)
    }

    /// Asks Supabase Auth to change the sign-in email. GoTrue emails a confirmation link
    /// and keeps the old address until it is opened, so the session's email is unchanged
    /// here; the next token refresh picks up the new one.
    func updateEmail(accessToken: String, newEmail: String) async throws {
        let email = try validateEmail(newEmail)
        _ = try await send("PUT", "/auth/v1/user", body: ["email": email], accessToken: accessToken)
    }

    /// Revokes refresh tokens server-side. Local state is cleared by `AuthStore` even
    /// when this best-effort network request fails, so sign-out always completes.
    func signOut(accessToken: String) async throws {
        _ = try await send("POST", "/auth/v1/logout?scope=global", body: [:], accessToken: accessToken)
    }

    /// Starts the privileged deletion workflow. The Edge Function owns the service-role
    /// credential and removes application data before deleting the Auth user.
    func deleteAccount(accessToken: String) async throws {
        _ = try await send("POST", "/functions/v1/delete-account", body: [:], accessToken: accessToken)
    }

    private func validateCredentials(email: String, password: String) throws -> String {
        let email = try validateEmail(email)
        guard !password.isEmpty, password.count <= 256 else {
            throw AuthError(message: "Enter your password.")
        }
        return email
    }

    private func validateEmail(_ email: String) throws -> String {
        let normalized = BackendSecurity.normalizedEmail(email)
        guard BackendSecurity.isValidEmail(normalized) else {
            throw AuthError(message: "Enter a valid email address.")
        }
        return normalized
    }

    // MARK: Networking

    private func post(_ path: String, body: [String: String]) async throws -> Data {
        try await send("POST", path, body: body)
    }

    private func send(_ method: String, _ path: String, body: [String: String], accessToken: String? = nil) async throws -> Data {
        guard SupabaseConfig.isConfigured else {
            throw AuthError(message: "Supabase isn't configured yet. Add your project URL and anon key in SupabaseConfig.")
        }
        guard let url = URL(string: SupabaseConfig.url + path) else {
            throw AuthError(message: "Invalid Supabase URL.")
        }

        let bearer: String
        if let accessToken {
            bearer = accessToken
        } else {
            bearer = SupabaseConfig.anonKey
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(SupabaseConfig.anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            BackendSecurity.log("Auth network request failed", error: error)
            throw AuthError(message: "Couldn't reach the server. Check your connection.")
        }

        guard let http = response as? HTTPURLResponse else {
            throw AuthError(message: "No response from the server.")
        }
        guard (200..<300).contains(http.statusCode) else {
            BackendSecurity.log("Auth request rejected", statusCode: http.statusCode)
            if let decoded = try? JSONDecoder().decode(GoTrueError.self, from: data) {
                throw AuthError(message: decoded.text, statusCode: http.statusCode)
            }
            throw AuthError(message: "Request failed (\(http.statusCode)).", statusCode: http.statusCode)
        }
        return data
    }
}

// MARK: - Secure auth storage

enum AuthSessionStore {
    private static let service = "com.tripsplit.auth"
    private static let account = "session"

    static func load() -> AuthSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            if status != errSecItemNotFound {
                BackendSecurity.log("Keychain session read failed", statusCode: Int(status))
            }
            return nil
        }
        guard let session = try? JSONDecoder().decode(AuthSession.self, from: data) else {
            BackendSecurity.log("Discarded an invalid Keychain session")
            delete()
            return nil
        }
        return session
    }

    @discardableResult
    static func save(_ session: AuthSession) -> Bool {
        guard let data = try? JSONEncoder().encode(session) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            attributes.forEach { add[$0.key] = $0.value }
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                BackendSecurity.log("Keychain session write failed", statusCode: Int(addStatus))
                return false
            }
            return true
        }
        guard status == errSecSuccess else {
            BackendSecurity.log("Keychain session update failed", statusCode: Int(status))
            return false
        }
        return true
    }

    @discardableResult
    static func delete() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            BackendSecurity.log("Keychain session deletion failed", statusCode: Int(status))
            return false
        }
        return true
    }
}

// MARK: - Auth store

/// Holds the current session and persists it across launches. The settings screen
/// gates its content on `isAuthenticated`.
@MainActor
@Observable
final class AuthStore {
    private let storageKey = "tripsplit.authSession"

    var session: AuthSession?
    /// The intent behind the most recent authentication change, consumed by coordinators.
    private(set) var lastAuthIntent: AuthIntent?
    /// Apple prefill belongs to this successful authentication attempt, never to
    /// a device-wide UserDefaults key that another account could inherit.
    private(set) var pendingDisplayName: String?

    func clearPendingDisplayName() { pendingDisplayName = nil }

    /// Injectable only so the local-first sign-out contract can be tested without
    /// contacting Docker or production. App instances use Supabase global revocation.
    @ObservationIgnored private let remoteSessionRevoker: @Sendable (String) async throws -> Void

    /// The in-flight token refresh, if any. Concurrent callers (e.g. the several saves a
    /// single trip creation fires) share one refresh instead of each hitting Supabase —
    /// its refresh-token rotation invalidates the old token, so parallel refreshes would
    /// collide and fail, leaving some writes unauthenticated.
    @ObservationIgnored private var refreshTask: Task<AuthSession, Error>?

    var isAuthenticated: Bool { session != nil }
    var email: String? { session?.email }

    init(
        remoteSessionRevoker: @escaping @Sendable (String) async throws -> Void = { accessToken in
            try await AuthService.shared.signOut(accessToken: accessToken)
        },
        restorePersistedSession: Bool = true,
        preloadedSession: AuthSession? = nil
    ) {
        self.remoteSessionRevoker = remoteSessionRevoker
        UserDefaults.standard.removeObject(forKey: "pendingAppleDisplayName")
        guard restorePersistedSession else { return }
        if AppStoreDemoData.isEnabled {
            session = AuthSession(
                accessToken: AppStoreDemoData.localAccessToken,
                refreshToken: "local-demo-only",
                email: "reviewer@tripsplit.app"
            )
            lastAuthIntent = .sessionRestored
        } else if let preloadedSession {
            session = preloadedSession
            lastAuthIntent = .sessionRestored
        } else if let saved = AuthSessionStore.load() {
            session = saved
            lastAuthIntent = .sessionRestored
        } else if let data = UserDefaults.standard.data(forKey: storageKey),
                  let saved = try? JSONDecoder().decode(AuthSession.self, from: data) {
            // One-time migration from the previous UserDefaults storage.
            persist(saved)
            UserDefaults.standard.removeObject(forKey: storageKey)
            lastAuthIntent = .sessionRestored
        }
    }

    func signIn(email: String, password: String) async throws {
        pendingDisplayName = nil
        lastAuthIntent = .existingSignIn
        persist(try await AuthService.shared.signIn(email: email, password: password))
    }

    /// Returns `true` when the user was signed in immediately, `false` when they must
    /// confirm their email first.
    func signUp(email: String, password: String) async throws -> Bool {
        pendingDisplayName = nil
        let outcome = try await AuthService.shared.signUp(email: email, password: password)
        // The sign-up card states that creating an account accepts the current terms.
        LegalAcceptance.recordSignUp(email: email)
        switch outcome {
        case .signedIn(let session):
            lastAuthIntent = .newRegistration
            persist(session)
            return true
        case .needsConfirmation:
            return false
        }
    }

    func resetPassword(email: String) async throws {
        try await AuthService.shared.resetPassword(email: email)
    }

    func resendConfirmation(email: String) async throws {
        try await AuthService.shared.resendConfirmation(email: email)
    }

    func signInWithApple(identityToken: String, nonce: String, displayName: String? = nil) async throws {
        pendingDisplayName = nil
        let session = try await AuthService.shared.signInWithApple(identityToken: identityToken, nonce: nonce)
        pendingDisplayName = displayName
        // Profile/completion state determines whether setup is needed. Apple may
        // return a name for an existing account, or none for a newly linked one.
        lastAuthIntent = .existingSignIn
        persist(session)
    }

    /// Reads and clears the last recorded auth intent so it is not processed twice.
    func consumeAuthIntent() -> AuthIntent? {
        let intent = lastAuthIntent
        lastAuthIntent = nil
        return intent
    }

    func refreshSession() async throws -> AuthSession {
        // Coalesce concurrent refreshes onto a single request (see `refreshTask`).
        if let refreshTask {
            return try await refreshTask.value
        }
        guard let session else {
            throw AuthError(message: "You need to be signed in.")
        }
        let task = Task { () throws -> AuthSession in
            defer { self.refreshTask = nil }
            let refreshed = try await AuthService.shared.refreshSession(
                refreshToken: session.refreshToken,
                email: session.email
            )
            self.persist(refreshed)
            return refreshed
        }
        refreshTask = task
        return try await task.value
    }

    /// Changes the signed-in user's password. The current password is verified by
    /// re-authenticating (which also yields a fresh access token to perform the update).
    func changePassword(current: String, new: String) async throws {
        guard let email = session?.email else {
            throw AuthError(message: "You need to be signed in to change your password.")
        }

        let verified: AuthSession
        do {
            verified = try await AuthService.shared.signIn(email: email, password: current)
        } catch let error as AuthError where error.message.lowercased().contains("credential") {
            throw AuthError(message: "Your current password is incorrect.")
        }

        try await AuthService.shared.updatePassword(accessToken: verified.accessToken, newPassword: new)
        persist(verified)
    }

    /// Requests a new sign-in email. Like a password change, the current password is
    /// verified by re-authenticating so a borrowed unlocked phone can't move the account.
    func changeEmail(currentPassword: String, newEmail: String) async throws {
        guard let email = session?.email else {
            throw AuthError(message: "You need to be signed in to change your email.")
        }
        guard BackendSecurity.normalizedEmail(newEmail) != BackendSecurity.normalizedEmail(email) else {
            throw AuthError(message: "That is already your sign-in email.")
        }

        let verified: AuthSession
        do {
            verified = try await AuthService.shared.signIn(email: email, password: currentPassword)
        } catch let error as AuthError where error.message.lowercased().contains("credential") {
            throw AuthError(message: "Your current password is incorrect.")
        }

        try await AuthService.shared.updateEmail(accessToken: verified.accessToken, newEmail: newEmail)
        persist(verified)
    }

    /// Removes device credentials synchronously so the UI leaves the account immediately.
    /// Supabase's global token revocation remains best-effort and continues independently;
    /// a stopped local development stack can no longer hold the user on Settings.
    func signOut() {
        let accessToken = session?.accessToken
        clearLocalSession()

        if let accessToken {
            Task { [remoteSessionRevoker] in
                do {
                    try await remoteSessionRevoker(accessToken)
                } catch {
                    BackendSecurity.log("Remote session revocation failed during sign-out", error: error)
                }
            }
        }
    }

    /// Requires the current password so deletion is backed by recent authentication.
    /// The backend deletes the Auth user last; only then is the local session removed.
    func deleteAccount(currentPassword: String) async throws {
        guard let email = session?.email else {
            throw AuthError(message: "You need to be signed in.")
        }
        let verified = try await AuthService.shared.signIn(email: email, password: currentPassword)
        try await AuthService.shared.deleteAccount(accessToken: verified.accessToken)
        clearLocalSession()
    }

    private func persist(_ session: AuthSession) {
        self.session = session
        AuthSessionStore.save(session)
        UserDefaults.standard.removeObject(forKey: storageKey)
    }

    private func clearLocalSession() {
        refreshTask?.cancel()
        refreshTask = nil
        session = nil
        lastAuthIntent = nil
        pendingDisplayName = nil
        AuthSessionStore.delete()
        UserDefaults.standard.removeObject(forKey: storageKey)
    }
}

// MARK: - Auth view

/// The sign-in / sign-up / forgot-password screen shown until the user logs in.
struct AuthView: View {
    @Environment(AuthStore.self) private var auth

    enum Mode {
        case signIn, signUp, forgot

        var title: String {
            switch self {
            case .signIn: "Welcome back"
            case .signUp: "Create an account"
            case .forgot: "Reset password"
            }
        }

        var action: String {
            switch self {
            case .signIn: "Sign in"
            case .signUp: "Create account"
            case .forgot: "Send reset link"
            }
        }
    }

    init(initialMode: Mode = .signIn) { _mode = State(initialValue: initialMode) }

    @State private var mode: Mode = .signIn
    @State private var email = ""
    @State private var password = ""
    @State private var showsPassword = false
    @State private var errorMessage: String?
    @State private var infoMessage: String?
    @State private var awaitingConfirmationEmail: String?
    @State private var resendCooldown = 0
    @State private var isResending = false
    @State private var isWorking = false
    @State private var showPrivacyPolicy = false
    @State private var showTermsOfUse = false
    /// Raw nonce for the in-flight Apple request; its SHA-256 goes to Apple, the raw
    /// value to Supabase so GoTrue can verify the identity token's `nonce` claim.
    @State private var appleNonce = ""
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focusedField: AuthField?

    private enum AuthField: Hashable { case email, password }

    private var canSubmit: Bool {
        guard !email.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        return mode == .forgot || !password.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                brandHeader

                card
                    .animation(.snappy, value: mode)

                HStack(spacing: 20) {
                    Button("Terms of Use") { showTermsOfUse = true }
                    Button("Privacy Policy") { showPrivacyPolicy = true }
                }
                .font(.app(.footnote, .semibold))
                .foregroundStyle(.secondary)
            }
            .padding()
            .padding(.top, 24)
            .padding(.bottom, 80) // Clearance for the floating dock.
        }
        .sheet(isPresented: $showPrivacyPolicy) { PrivacyPolicyView() }
        .sheet(isPresented: $showTermsOfUse) { LegalDocumentSheet(document: .termsOfUse) }
    }

    /// The app mark above the card, mirroring the reference's "Product Inc." lockup.
    private var brandHeader: some View {
        VStack(spacing: 12) {
            Image("SplashLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 58, height: 58)
                .clipShape(.rect(cornerRadius: 16, style: .continuous))
            Text("TripSplit")
                .font(.app(.headline))
        }
        .padding(.top, 12)
    }

    /// The single centered card: title, subtitle, fields, primary action, and the
    /// sign-in/sign-up switch link at the bottom.
    private var card: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Text(LocalizedStringKey(mode.title))
                    .font(.app(.title, .bold))
                Text(LocalizedStringKey(subtitle))
                    .font(.app(.subheadline))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.bottom, 8)

            VStack(alignment: .leading, spacing: 6) {
                Text("Email")
                    .font(.app(.caption, .semibold))
                    .foregroundStyle(Theme.textSecondary)
                field(placeholder: "name@example.com", text: $email, isSecure: false)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(mode == .forgot ? .go : .next)
                    .focused($focusedField, equals: .email)
                    .onSubmit { mode == .forgot ? submit() : (focusedField = .password) }
            }

            if mode != .forgot {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Password")
                        .font(.app(.caption, .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    field(placeholder: mode == .signUp ? "At least 8 characters" : "Enter your password",
                          text: $password, isSecure: !showsPassword)
                        .textContentType(mode == .signUp ? .newPassword : .password)
                        .submitLabel(.go)
                        .focused($focusedField, equals: .password)
                        .onSubmit { if canSubmit { submit() } }
                    Button { showsPassword.toggle() } label: {
                        Label(showsPassword ? "Hide password" : "Show password",
                              systemImage: showsPassword ? "eye.slash" : "eye")
                            .font(.app(.caption, .semibold))
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    if mode == .signUp {
                        Label("Use at least 8 characters.",
                              systemImage: BackendSecurity.isStrongPassword(password) ? "checkmark.circle.fill" : "info.circle")
                            .font(.app(.caption))
                            .foregroundStyle(BackendSecurity.isStrongPassword(password) ? Theme.positive : Theme.textSecondary)
                    }
                }
            }

            if let confirmationEmail = awaitingConfirmationEmail {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Check your inbox", systemImage: "envelope.badge.fill")
                        .font(.app(.subheadline, .semibold))
                        .foregroundStyle(Theme.positive)
                    Text("We sent a confirmation link to \(Text(verbatim: confirmationEmail)). Confirm your email, then sign in below.")
                        .font(.app(.footnote))
                        .foregroundStyle(.primary)
                    Button {
                        resendConfirmation(for: confirmationEmail)
                    } label: {
                        HStack(spacing: 6) {
                            if isResending { ProgressView().controlSize(.small) }
                            Text(resendCooldown > 0 ? "Resend email in \(resendCooldown)s" : "Resend confirmation email")
                                .font(.app(.footnote, .semibold))
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                    .disabled(isResending || resendCooldown > 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Theme.positive.opacity(0.12), in: .rect(cornerRadius: 12))
            }
            if let infoMessage {
                banner(infoMessage, icon: "checkmark.circle.fill", color: Theme.positive)
            }
            if let errorMessage {
                banner(errorMessage, icon: "exclamationmark.triangle.fill", color: Theme.negative)
            }

            primaryButton

            if mode == .signUp {
                // The documents themselves open from the links under the card.
                Text("By creating an account, you confirm you are at least 16 and agree to the Terms of Use and Privacy Policy.")
                    .font(.app(.footnote))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if mode != .forgot && SupabaseConfig.appleSignInEnabled {
                orDivider
                appleButton
            }

            if mode == .signIn {
                Button("Forgot password?") { switchMode(.forgot) }
                    .font(.app(.subheadline))
                    .foregroundStyle(.secondary)
            }

            switchModeFooter
                .padding(.top, 8)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .readableSurface(cornerRadius: Theme.cardRadius)
    }

    private var subtitle: String {
        switch mode {
        case .signIn: "Sign in to your account"
        case .signUp: "Start splitting trip expenses with friends"
        case .forgot: "Enter your email and we'll send a reset link."
        }
    }

    private func field(placeholder: LocalizedStringKey, text: Binding<String>, isSecure: Bool) -> some View {
        Group {
            if isSecure {
                SecureField(placeholder, text: text)
            } else {
                TextField(placeholder, text: text)
            }
        }
        .font(.app(.body))
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.secondary.opacity(0.1), in: .rect(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(.secondary.opacity(0.25), lineWidth: 1)
        )
    }

    private var primaryButton: some View {
        Button(action: submit) {
            HStack(spacing: 8) {
                if isWorking { ProgressView().tint(Theme.onAccent) }
                Text(LocalizedStringKey(isWorking ? "Please wait…" : mode.action))
                    .font(.app(.headline))
                    .foregroundStyle(Theme.onAccent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
        }
        .buttonStyle(.plain)
        .actionFill(tint: Theme.accent, in: .rect(cornerRadius: 14))
        .disabled(!canSubmit || isWorking)
        .opacity(canSubmit && !isWorking ? 1 : 0.5)
    }

    private var orDivider: some View {
        HStack(spacing: 12) {
            Rectangle().fill(.secondary.opacity(0.25)).frame(height: 1)
            Text("or")
                .font(.app(.footnote))
                .foregroundStyle(.secondary)
            Rectangle().fill(.secondary.opacity(0.25)).frame(height: 1)
        }
    }

    private var appleButton: some View {
        SignInWithAppleButton(mode == .signUp ? .signUp : .signIn) { request in
            appleNonce = Self.randomNonce()
            request.requestedScopes = [.fullName, .email]
            request.nonce = SHA256.hash(data: Data(appleNonce.utf8))
                .map { String(format: "%02x", $0) }
                .joined()
        } onCompletion: { result in
            handleAppleResult(result)
        }
        .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
        // Recreate the button when the label should change — UIKit-backed, so SwiftUI
        // won't re-render "Sign in" ↔ "Sign up" on its own.
        .id(mode == .signUp)
        .frame(height: 48)
        .clipShape(.rect(cornerRadius: 14))
        .disabled(isWorking)
    }

    private static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func handleAppleResult(_ result: Result<ASAuthorization, Error>) {
        switch result {
        case .success(let authorization):
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                  let tokenData = credential.identityToken,
                  let identityToken = String(data: tokenData, encoding: .utf8) else {
                errorMessage = "Apple didn't return a usable credential. Try again."
                return
            }
            let display = credential.fullName.map {
                [$0.givenName, $0.familyName].compactMap(\.self).joined(separator: " ")
            }.flatMap { $0.isEmpty ? nil : $0 }
            errorMessage = nil
            infoMessage = nil
            isWorking = true
            let nonce = appleNonce
            Task {
                do {
                    try await auth.signInWithApple(identityToken: identityToken, nonce: nonce, displayName: display)
                } catch {
                    errorMessage = (error as? AuthError)?.message ?? error.localizedDescription
                }
                isWorking = false
            }
        case .failure(let error):
            // A user-cancelled sheet is not an error worth surfacing.
            if let authError = error as? ASAuthorizationError, authError.code == .canceled { return }
            errorMessage = error.localizedDescription
        }
    }

    /// Consistent account vocabulary across every authentication mode.
    @ViewBuilder
    private var switchModeFooter: some View {
        switch mode {
        case .signIn:
            HStack(spacing: 5) {
                Text("Don't have an account?")
                    .foregroundStyle(.secondary)
                Button("Create account") { switchMode(.signUp) }
                    .fontWeight(.semibold)
            }
            .font(.app(.subheadline))
        case .signUp:
            HStack(spacing: 5) {
                Text("Already have an account?")
                    .foregroundStyle(.secondary)
                Button("Sign in") { switchMode(.signIn) }
                    .fontWeight(.semibold)
            }
            .font(.app(.subheadline))
        case .forgot:
            Button("Back to sign in") { switchMode(.signIn) }
                .font(.app(.subheadline))
        }
    }

    private func banner(_ text: String, icon: String, color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.app(.footnote, .medium))
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(color.opacity(0.12), in: .rect(cornerRadius: 12))
    }

    private func switchMode(_ newMode: Mode) {
        mode = newMode
        errorMessage = nil
        infoMessage = nil
        if newMode != .signIn { awaitingConfirmationEmail = nil }
    }

    private func resendConfirmation(for targetEmail: String) {
        guard !isResending, resendCooldown == 0 else { return }
        errorMessage = nil
        infoMessage = nil
        isResending = true
        Task {
            do {
                try await auth.resendConfirmation(email: targetEmail)
                infoMessage = String(localized: "Confirmation email resent.")
                resendCooldown = 30
                Task {
                    while resendCooldown > 0 {
                        try? await Task.sleep(for: .seconds(1))
                        guard !Task.isCancelled else { return }
                        resendCooldown = max(0, resendCooldown - 1)
                    }
                }
            } catch {
                errorMessage = (error as? AuthError)?.message ?? error.localizedDescription
            }
            isResending = false
        }
    }

    private func submit() {
        errorMessage = nil
        infoMessage = nil
        isWorking = true
        let currentMode = mode
        let normalizedEmail = BackendSecurity.normalizedEmail(email)
        Task {
            do {
                switch currentMode {
                case .signIn:
                    try await auth.signIn(email: email, password: password)
                case .signUp:
                    let signedIn = try await auth.signUp(email: email, password: password)
                    if !signedIn {
                        switchMode(.signIn)
                        awaitingConfirmationEmail = normalizedEmail
                    }
                case .forgot:
                    try await auth.resetPassword(email: email)
                    switchMode(.signIn)
                    infoMessage = "If an account exists for that email, a reset link is on its way."
                }
            } catch {
                errorMessage = (error as? AuthError)?.message ?? error.localizedDescription
            }
            isWorking = false
        }
    }
}

/// One reusable, contextual account surface for every gated action. Presenters can
/// supply the reason the sheet appeared; successful authentication dismisses it and
/// lets the presenting screen replay its pending intent.
struct AuthenticationSheet: View {
    var reason: LocalizedStringKey = "Sign in to continue."
    var initialMode: AuthView.Mode = .signIn

    @Environment(AuthStore.self) private var auth
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                VStack(spacing: 0) {
                    Label(reason, systemImage: "lock.open.fill")
                        .font(.app(.subheadline, .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .padding(.top, 8)
                    AuthView(initialMode: initialMode)
                }
            }
            .navigationTitle("Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not now") { dismiss() }
                }
            }
        }
        .onChange(of: auth.isAuthenticated) { _, signedIn in
            if signedIn { dismiss() }
        }
    }
}
// MARK: - Change password view

/// A sheet that lets a signed-in user change their password by confirming their
/// current one and entering (and re-entering) a new one.
/// Change-email sheet, opened from Login & security.
struct ChangeEmailView: View {
    @Environment(AuthStore.self) private var auth
    @Environment(\.dismiss) private var dismiss

    @State private var newEmail = ""
    @State private var password = ""
    @State private var errorMessage: String?
    @State private var isWorking = false
    @State private var sentTo: String?

    private var canSubmit: Bool {
        BackendSecurity.isValidEmail(BackendSecurity.normalizedEmail(newEmail)) && !password.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                if let sentTo {
                    Section {
                        Label("Confirmation sent", systemImage: "envelope.badge.fill")
                            .font(.app(.headline))
                        Text("Open the link we sent to \(Text(verbatim: sentTo)) to finish. Until then you keep signing in with your current email.")
                            .font(.app(.footnote))
                    }
                } else {
                    Section {
                        TextField("New email", text: $newEmail)
                            .textContentType(.emailAddress)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: {
                        Text("New email")
                    } footer: {
                        Text("We'll send a confirmation link to the new address. Your sign-in email changes only after you open it.")
                    }

                    Section("Confirm your identity") {
                        SecureField("Current password", text: $password)
                            .textContentType(.password)
                    }

                    if let errorMessage {
                        Text(verbatim: errorMessage)
                            .font(.app(.footnote))
                            .foregroundStyle(Theme.negative)
                    }
                }
            }
            .navigationTitle("Change Email")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isWorking)
            .toolbar {
                if sentTo == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }.disabled(isWorking)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if sentTo != nil {
                        Button("Done") { dismiss() }
                    } else if isWorking {
                        ProgressView().accessibilityLabel("Sending confirmation")
                    } else {
                        Button("Send") { submit() }.disabled(!canSubmit)
                    }
                }
            }
        }
    }

    private func submit() {
        errorMessage = nil
        isWorking = true
        let target = BackendSecurity.normalizedEmail(newEmail)
        Task {
            do {
                try await auth.changeEmail(currentPassword: password, newEmail: target)
                sentTo = target
            } catch {
                errorMessage = (error as? AuthError)?.message ?? "Your email could not be changed. Try again."
            }
            isWorking = false
        }
    }
}

struct ChangePasswordView: View {
    @Environment(AuthStore.self) private var auth
    @Environment(\.dismiss) private var dismiss

    @State private var current = ""
    @State private var newPassword = ""
    @State private var confirm = ""
    @State private var errorMessage: String?
    @State private var isWorking = false

    private var passwordsMatch: Bool { newPassword == confirm }

    private var canSubmit: Bool {
        !current.isEmpty && BackendSecurity.isStrongPassword(newPassword) && passwordsMatch
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Current password") {
                    SecureField("Current password", text: $current)
                        .textContentType(.password)
                }

                Section {
                    SecureField("New password", text: $newPassword)
                        .textContentType(.newPassword)
                    SecureField("Confirm new password", text: $confirm)
                        .textContentType(.newPassword)
                } header: {
                    Text("New password")
                } footer: {
                    Text("Must be at least 8 characters.")
                }

                if !confirm.isEmpty && !passwordsMatch {
                    Text("New passwords don't match.")
                        .font(.app(.footnote))
                        .foregroundStyle(Color(hex: 0xEF4444))
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.app(.footnote))
                        .foregroundStyle(Color(hex: 0xEF4444))
                }
            }
            .navigationTitle("Change Password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView()
                    } else {
                        Button("Save") { submit() }
                            .disabled(!canSubmit)
                    }
                }
            }
        }
    }

    private func submit() {
        errorMessage = nil
        isWorking = true
        Task {
            do {
                try await auth.changePassword(current: current, new: newPassword)
                dismiss()
            } catch {
                errorMessage = (error as? AuthError)?.message ?? error.localizedDescription
            }
            isWorking = false
        }
    }
}


