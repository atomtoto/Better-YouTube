import AuthenticationServices
import CryptoKit
import Foundation
import Security
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Errors

enum AuthError: LocalizedError {
    case missingClientId
    case clientIdIsURL
    case invalidClientId
    case cancelled
    case consentDenied(String?)
    /// Signed in, but without the permission the app runs on.
    case scopeDeclined
    case exchangeFailed(String)
    /// Google rejected the credentials themselves (expired or revoked refresh token).
    case tokenRejected(String)
    /// Google signed you in, but the credentials couldn't be kept on this device.
    case credentialsNotStored

    var errorDescription: String? {
        switch self {
        case .missingClientId:
            return String(localized: "Add your Google OAuth client ID in Settings before signing in.")
        case .clientIdIsURL:
            return String(localized: "This is a web address, not an OAuth client ID. In Google Cloud, copy the Client ID value only; it ends in .apps.googleusercontent.com.")
        case .invalidClientId:
            return String(localized: "That doesn't look like an Apple-platform OAuth client ID. Copy the Client ID value ending in .apps.googleusercontent.com.")
        case .cancelled:
            return String(localized: "Sign-in was cancelled.")
        case .scopeDeclined:
            return String(localized: """
            Google signed you in without the YouTube permission, which leaves the app able to do \
            nothing with the account. On the consent screen there is a tick box — "See, edit, and \
            permanently delete your YouTube videos, ratings, comments and captions" — and it has \
            to be ticked before Continue. Sign in again and tick it.
            """)
        case .consentDenied(let reason):
            if reason == "access_denied" {
                return String(localized: """
                Google refused the consent screen (access_denied). While the OAuth consent screen is \
                in Testing, only accounts listed as test users can sign in. Publish it under Google \
                Auth Platform → Audience, after filling in Branding with the values linked from \
                Settings → Account, or add your Google account under Test users.
                """)
            }
            if let reason {
                return String(localized: "Google refused the sign-in request (\(reason)).")
            }
            return String(localized: "Google refused the sign-in request.")
        case .exchangeFailed(let message):
            return message
        case .tokenRejected(let message):
            return message
        case .credentialsNotStored:
            return String(localized: "Your sign-in couldn't be saved on this device, so it wouldn't survive a restart. Check that the app is allowed to use the keychain, then sign in again.")
        }
    }
}

// MARK: - Token storage

struct OAuthTokens: Codable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date
    /// The scopes Google actually granted, space-separated, as it reports them back.
    ///
    /// Not the same thing as the scopes that were asked for. Google's consent screen puts a
    /// tick box against each sensitive permission, and leaving one unticked still produces a
    /// perfectly valid token — one that 403s on everything the app does with it.
    var grantedScope: String?

    /// Treat tokens as expired a minute early so a request never races the expiry.
    var isExpired: Bool { Date() >= expiresAt.addingTimeInterval(-60) }

    /// Whether Google handed over a particular permission.
    func grants(_ scope: String) -> Bool {
        grantedScope?.split(separator: " ").contains { $0 == scope } ?? false
    }
}

/// Tokens live in the keychain rather than UserDefaults — they're credentials. See `Keychain`,
/// which is where the awkward parts of that are dealt with.
enum KeychainStore {
    private static let service = "com.atomtoto.BetterYouTube.oauth"
    private static let account = "google"

    /// Whether the tokens are now in the keychain. A sign-in that isn't stored isn't a sign-in:
    /// the app would look signed in until the next launch, and then be signed out with nothing
    /// said, so the caller has to be told.
    @discardableResult
    static func save(_ tokens: OAuthTokens) -> Bool {
        guard let data = try? JSONEncoder().encode(tokens) else { return false }
        return Keychain.save(data, service: service, account: account) == errSecSuccess
    }

    static func load() -> OAuthTokens? {
        guard let data = Keychain.load(service: service, account: account) else { return nil }
        return try? JSONDecoder().decode(OAuthTokens.self, from: data)
    }

    static func clear() {
        Keychain.delete(service: service, account: account)
    }
}

/// Where the sign-in is kept between launches, and what is dropped with it. The app's own is the
/// keychain; a test passes one of its own, so that it never signs anybody out.
@MainActor
struct SignInStorage {
    var load: () -> OAuthTokens?
    var save: (OAuthTokens) -> Bool
    var clear: () -> Void
}

// MARK: - Presentation anchor

/// Keep the window captured on the main actor when sign-in starts. AuthenticationServices may
/// ask for it on another executor, where looking up AppKit/UIKit state would be unsafe.
final class WebAuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchor: ASPresentationAnchor

    init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor
    }
}

/// `start()` can fail before the system calls its completion handler. If it later calls the
/// handler too, a checked continuation must still be resumed only once.
/// Safe to call from any thread — its state is behind the lock — which is where the
/// authentication session may call it from.
private final class WebAuthCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?

    init(_ continuation: CheckedContinuation<URL, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<URL, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}

// MARK: - Service

/// Google sign-in for installed apps: OAuth 2.0 authorization code flow with PKCE, no client secret.
/// Reads the signed-in user's subscriptions, playlists and liked videos, and manages the one
/// playlist the app keeps as its Watch Later — which is why the scope is read/write.
@MainActor
final class GoogleAuthService: ObservableObject {
    static let shared = GoogleAuthService()

    @Published private(set) var isSignedIn: Bool = false
    /// Why the app signed itself out, when it wasn't you. Google rejecting a saved sign-in looks
    /// from the outside like the app losing it at random, and the usual cause has a fix worth
    /// naming. Cleared by the next successful sign-in.
    @Published private(set) var lastSignOutReason: String?

    /// What a rejected refresh token almost always means here.
    private static var testingExpiryExplanation: String {
        String(localized: """
        Google stopped accepting the saved sign-in. While the OAuth consent screen is in Testing, \
        refresh tokens expire after seven days. Publish it under Google Auth Platform → Audience, \
        after filling in Branding with the values linked from Settings → Account, and \
        this stops. Sign in again to carry on.
        """)
    }
    @Published var clientId: String {
        didSet { UserDefaults.standard.set(clientId, forKey: Self.clientIdKey) }
    }

    /// Synced through iCloud, so that it is only pasted once — see `ICloudSyncService`. It names
    /// the Cloud project and opens nothing by itself: the tokens, which do, stay in the keychain.
    static let clientIdKey = "google_oauth_client_id"
    private static let grantedScopeKey = "google_oauth_granted_scope"
    /// Read/write: the app creates and edits its own Watch Later playlist. `youtube.readonly`
    /// would only let it read, and a token granted for that scope can never be upgraded in
    /// place — see `discardTokensGrantedForAnotherScope`.
    ///
    /// `force-ssl` rather than plain `youtube` because it is the wider of the two — "See, edit,
    /// and permanently delete your YouTube videos, ratings, comments and captions" — and it is
    /// the one every endpoint this app touches accepts. Ratings and comments are the places
    /// where plain `youtube` can come back 403 for lack of permission.
    private static let scope = "https://www.googleapis.com/auth/youtube.force-ssl"
    private static let authEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
    private static let tokenEndpoint = "https://oauth2.googleapis.com/token"

    private var session: ASWebAuthenticationSession?
    /// Keep the presentation provider alive until the authentication session ends.
    private var presenter: WebAuthPresenter?
    private var tokens: OAuthTokens? {
        didSet { isSignedIn = tokens != nil || DemoMode.isRunning }
    }

    private let storage: SignInStorage
    /// Asks Google for new tokens, unless a test answers for it.
    private lazy var refresher: @MainActor (String) async throws -> OAuthTokens = { [unowned self] in
        try await refresh(refreshToken: $0)
    }
    /// The renewal under way, which every request that needs a token waits for.
    private var renewal: Task<String?, Never>?

    /// A real sign-in, as opposed to the demo's account, which only stands in for one.
    var hasRealSignIn: Bool { tokens != nil }

    private convenience init() {
        self.init(storage: SignInStorage(
            load: { KeychainStore.load() },
            save: { KeychainStore.save($0) },
            clear: {
                KeychainStore.clear()
                UserDefaults.standard.removeObject(forKey: Self.grantedScopeKey)
                AccountLibraryCache.shared.clearAccount()
            }
        ))
    }

    init(storage: SignInStorage, refresher: (@MainActor (String) async throws -> OAuthTokens)? = nil) {
        self.storage = storage
        self.clientId = UserDefaults.standard.string(forKey: Self.clientIdKey) ?? ""
        self.tokens = storage.load()
        self.isSignedIn = tokens != nil || DemoMode.isRunning
        if let refresher { self.refresher = refresher }
        discardTokensGrantedForAnotherScope()
    }

    /// The demo shows an account of its own, so while one runs the app is signed in as far as
    /// any screen can tell. The real tokens stay in the keychain, unused, until it ends.
    func demoModeChanged() {
        isSignedIn = tokens != nil || DemoMode.isRunning
    }

    /// A refresh token carries the scope it was granted with; asking for more later doesn't widen
    /// it, the request simply comes back 403. So when the scope the app asks for has changed since
    /// the token was issued — an update that added write access, say — the token is dropped and the
    /// user signs in once more. Without this the app would look signed in and refuse every write.
    private func discardTokensGrantedForAnotherScope() {
        guard let tokens else { return }
        // Membership, not equality: Google returns the granted scopes as a list, and hands back
        // more than was asked for often enough (`openid`, a profile scope) that comparing the
        // whole string would throw away a perfectly good sign-in on every launch.
        //
        // The token itself is the authority; the copy in the defaults is only a fallback for a
        // token stored before the scope was recorded in it. A copy that has gone missing — a
        // reset, an update, a defaults that were cleared — says nothing about the token.
        let granted = tokens.grantedScope ?? UserDefaults.standard.string(forKey: Self.grantedScopeKey)
        // Nothing says which scope the token carries. Signing out on that would throw away a
        // sign-in that may well be good; the scope is asked again by the first call that needs
        // it, where a refusal can be explained.
        guard let granted else { return }
        let holdsScope = granted.split(separator: " ").contains { $0 == Self.scope }
        guard !holdsScope else { return }
        signOut()
    }

    /// Diagnose pasted URLs before trying to turn the client ID into a callback URL scheme.
    var clientIdInputError: AuthError? { Self.inputError(in: clientId) }

    static func isClientID(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && inputError(in: value) == nil
    }

    private static func inputError(in clientId: String) -> AuthError? {
        let suffix = ".apps.googleusercontent.com"
        let trimmed = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.lowercased().hasPrefix("http") else { return .clientIdIsURL }
        guard trimmed.hasSuffix(suffix) else { return .invalidClientId }
        let prefix = String(trimmed.dropLast(suffix.count))
        guard !prefix.isEmpty,
              prefix.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte) ||
                  (97...122).contains(byte) || byte == 45
              }) else { return .invalidClientId }
        return nil
    }

    /// Google's iOS clients use the reversed client ID as their custom URL scheme.
    var redirectScheme: String? {
        guard clientIdInputError == nil else { return nil }
        let suffix = ".apps.googleusercontent.com"
        let trimmed = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(suffix) else { return nil }
        let prefix = String(trimmed.dropLast(suffix.count))
        return "com.googleusercontent.apps.\(prefix)"
    }

    // MARK: Sign in / out

    func signIn() async throws {
        let trimmedClientId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedClientId.isEmpty else { throw AuthError.missingClientId }
        if let inputError = clientIdInputError { throw inputError }
        guard let scheme = redirectScheme else { throw AuthError.invalidClientId }

        let verifier = Self.randomCodeVerifier()
        let redirectURI = "\(scheme):/oauth2redirect"

        guard var components = URLComponents(string: Self.authEndpoint) else {
            throw AuthError.exchangeFailed(String(localized: "Invalid authorization endpoint."))
        }
        components.queryItems = [
            URLQueryItem(name: "client_id", value: trimmedClientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.scope),
            URLQueryItem(name: "code_challenge", value: Self.codeChallenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent")
        ]
        guard let authURL = components.url else {
            throw AuthError.exchangeFailed(String(localized: "Could not build the sign-in URL."))
        }

        let callbackURL = try await authenticate(url: authURL, scheme: scheme)
        let callbackItems = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []

        // Google reports refusals on the redirect itself (e.g. error=access_denied), not as a failure.
        if let error = callbackItems.first(where: { $0.name == "error" })?.value {
            throw AuthError.consentDenied(error)
        }

        guard let code = callbackItems.first(where: { $0.name == "code" })?.value else {
            throw AuthError.cancelled
        }

        let tokens = try await exchange(
            code: code,
            verifier: verifier,
            redirectURI: redirectURI,
            clientId: trimmedClientId
        )

        // Google's consent screen puts a tick box against the YouTube permission, and leaving it
        // unticked still issues a valid token — one that 403s on every call the app makes. The
        // app used to record the scope it *asked* for and call itself signed in, so this showed
        // up as being thrown out again seconds later with no way to tell why. Refuse it here,
        // where the reason can still be explained.
        guard tokens.grants(Self.scope) else { throw AuthError.scopeDeclined }

        // The credentials have to be in the keychain before the app calls itself signed in: a
        // sign-in that isn't stored is a sign-in that ends at the next launch, silently.
        guard storage.save(tokens) else { throw AuthError.credentialsNotStored }
        UserDefaults.standard.set(tokens.grantedScope, forKey: Self.grantedScopeKey)
        // What Library kept from last time may be another account's.
        AccountLibraryCache.shared.clearAccount()
        renewal = nil
        self.tokens = tokens
        lastSignOutReason = nil
    }

    func signOut() {
        signOut(reason: nil)
    }

    /// `reason` is set only when the app is the one ending the session, so Settings can say what
    /// happened instead of leaving you to discover it.
    private func signOut(reason: String?) {
        storage.clear()
        renewal = nil
        tokens = nil
        lastSignOutReason = reason
        // Set outright rather than leaning on the observer: this also runs from `init`, where
        // property observers stay quiet.
        isSignedIn = DemoMode.isRunning
    }

    /// Called when Google refuses a request for lack of scope. The stored token can't be widened,
    /// so the only way forward is a fresh consent — the safety net for a token whose recorded
    /// scope and real scope have drifted apart.
    /// Whether the stored sign-in actually carries the permission the app asks for. When it
    /// does, a refusal for lack of permission is not something signing in again can mend, and
    /// the app must not throw the session away over it — that was a loop with no exit.
    var holdsRequestedScope: Bool {
        tokens?.grants(Self.scope) ?? false
    }

    /// `endpoint` is named in the message on purpose: a refusal says which call was refused, and
    /// without that the only way to find out is to guess.
    func signOutForInsufficientScope(endpoint: String) {
        signOut(reason: String(localized: """
        Google refused “\(endpoint)” for lack of permission, and a token's scope can't be widened \
        in place. This almost always means the YouTube tick box on the consent screen — "See, \
        edit, and permanently delete your YouTube videos, ratings, comments and captions" — was \
        left unticked. Sign in again and tick it before Continue.
        """))
    }

    /// Returns a valid access token, refreshing it first when needed. `nil` means "not signed in".
    func accessToken() async -> String? {
        guard let current = tokens else { return nil }
        guard current.isExpired else { return current.accessToken }
        return await renewAccessToken()
    }

    /// Refreshes whatever the stored token's expiry says — for a 401, which means Google has
    /// stopped honouring an access token that still looks good from here.
    func refreshedAccessToken() async -> String? {
        guard tokens != nil else { return nil }
        return await renewAccessToken()
    }

    /// One renewal at a time: a screen makes several requests at once, and each used to ask Google
    /// for a token of its own.
    private func renewAccessToken() async -> String? {
        if let renewal { return await renewal.value }
        let task = Task { await requestAccessToken() }
        renewal = task
        let token = await task.value
        if renewal == task { renewal = nil }
        return token
    }

    private func requestAccessToken() async -> String? {
        guard let refreshToken = tokens?.refreshToken else {
            signOut(reason: Self.testingExpiryExplanation)
            return nil
        }
        do {
            var refreshed = try await refresher(refreshToken)
            // Signed out, or in as someone else, while Google was answering. Kept, these tokens
            // signed the app back in to the account it had just been signed out of.
            guard tokens?.refreshToken == refreshToken else { return nil }
            // Google omits the refresh token on refresh responses; keep the original. It can
            // leave out the scope too, which doesn't mean the grant shrank.
            if refreshed.refreshToken == nil { refreshed.refreshToken = refreshToken }
            if refreshed.grantedScope == nil { refreshed.grantedScope = tokens?.grantedScope }
            // A write that fails leaves the item that was already there — the refresh token
            // included — so the sign-in survives the next launch all the same. There is nothing
            // to report, and nothing to throw away.
            _ = storage.save(refreshed)
            tokens = refreshed
            return refreshed.accessToken
        } catch AuthError.tokenRejected {
            guard tokens?.refreshToken == refreshToken else { return nil }
            // Revoked, or a Testing-mode refresh token past its 7-day life: ask for a fresh consent.
            signOut(reason: Self.testingExpiryExplanation)
            return nil
        } catch {
            // Transient failure (offline, 5xx): keep the session and retry on the next request.
            return nil
        }
    }

    // MARK: Private

    private func authenticate(url: URL, scheme: String) async throws -> URL {
        guard session == nil else {
            throw AuthError.exchangeFailed(String(localized: "A Google sign-in is already in progress."))
        }
        guard let anchor = Platform.keyWindow else {
            throw AuthError.exchangeFailed(String(localized: "Sign-in could not find the app window. Close this screen and try again."))
        }
        let presenter = WebAuthPresenter(anchor: anchor)
        self.presenter = presenter
        defer {
            session = nil
            self.presenter = nil
        }
        return try await withCheckedThrowingContinuation { continuation in
            let completion = WebAuthCompletion(continuation)
            // Sendable, so it carries no actor of its own: the session doesn't promise which thread
            // it answers on, and a main-actor closure answered elsewhere stops the app under Swift 6.
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme(scheme)) { @Sendable callbackURL, error in
                if let callbackURL {
                    completion.resume(.success(callbackURL))
                } else if let error {
                    // Closing Google's page is a change of mind rather than a failure.
                    let wasClosed = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                    completion.resume(.failure(wasClosed ? AuthError.cancelled : error))
                } else {
                    completion.resume(.failure(AuthError.cancelled))
                }
            }
            session.presentationContextProvider = presenter
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() {
                completion.resume(.failure(AuthError.exchangeFailed(String(localized: "Google sign-in could not start. Please try again."))))
            }
        }
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String?
        let expiresIn: Int
        /// What Google actually granted, which is not always what was asked for — see
        /// `OAuthTokens.grantedScope`.
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
            case scope
        }
    }

    private func exchange(code: String, verifier: String, redirectURI: String, clientId: String) async throws -> OAuthTokens {
        try await postToken(parameters: [
            "code": code,
            "client_id": clientId,
            "code_verifier": verifier,
            "grant_type": "authorization_code",
            "redirect_uri": redirectURI
        ])
    }

    private func refresh(refreshToken: String) async throws -> OAuthTokens {
        let trimmedClientId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await postToken(parameters: [
            "client_id": trimmedClientId,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token"
        ])
    }

    private func postToken(parameters: [String: String]) async throws -> OAuthTokens {
        guard let url = URL(string: Self.tokenEndpoint) else {
            throw AuthError.exchangeFailed(String(localized: "Invalid token endpoint."))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = parameters
            .map { "\($0.key)=\(Self.formEncode($0.value))" }
            .joined(separator: "&")
            .data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let message = Self.tokenFailureMessage(data, status: status)
            // 400/401 means Google rejected the grant itself, not a transient problem.
            throw (400...401).contains(status)
                ? AuthError.tokenRejected(message)
                : AuthError.exchangeFailed(message)
        }

        let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        return OAuthTokens(
            accessToken: decoded.accessToken,
            refreshToken: decoded.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(decoded.expiresIn)),
            grantedScope: decoded.scope
        )
    }

    /// What the token endpoint said went wrong, in a sentence. Its error body is JSON — a code in
    /// `error`, usually a sentence in `error_description` — and the body used to be shown as it
    /// came, braces and quotes included.
    nonisolated static func tokenFailureMessage(_ data: Data, status: Int) -> String {
        struct Failure: Decodable {
            let error: String?
            let errorDescription: String?

            enum CodingKeys: String, CodingKey {
                case error
                case errorDescription = "error_description"
            }
        }
        let failure = try? JSONDecoder().decode(Failure.self, from: data)
        switch (failure?.errorDescription, failure?.error) {
        case let (description?, code?) where !description.isEmpty:
            return String(localized: "Google refused the sign-in: \(description) (\(code)).")
        case let (description?, nil) where !description.isEmpty:
            return String(localized: "Google refused the sign-in: \(description).")
        case let (_, code?):
            return String(localized: "Google refused the sign-in (\(code)).")
        default:
            return String(localized: "Google's sign-in service answered with status \(status). Try again in a moment.")
        }
    }

    // MARK: PKCE helpers

    private static func randomCodeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 64)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    private static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
