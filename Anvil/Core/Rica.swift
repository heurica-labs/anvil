import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Where Rica lives. `ANVIL_RICA_URL` points Anvil at another server (local development).
nonisolated enum RicaConfig {
    static let defaultBaseURL = "https://chat.heurica.dev"

    static var baseURL: String {
        if let env = ProcessInfo.processInfo.environment["ANVIL_RICA_URL"]?.trimmingCharacters(in: .whitespaces), !env.isEmpty {
            return env.hasSuffix("/") ? String(env.dropLast()) : env
        }
        return defaultBaseURL
    }

    /// Anvil's API root on that server. Every path in docs/RICA-API.md is under it.
    static var apiURL: URL {
        URL(string: baseURL + "/api/anvil") ?? URL(string: defaultBaseURL + "/api/anvil")!
    }
}

/// What a sign-in started with: the device code to poll with, and what to show the user.
nonisolated struct RicaDeviceStart: Sendable {
    let deviceCode: String
    let userCode: String
    let verificationURI: String
    let verificationURIComplete: String?
    let interval: Int
    let expiresIn: Int
    /// The device key this sign-in uses (base64 of the raw P-256 key). Kept here, not in the store, until the
    /// sign-in is approved: a sign-in that is cancelled must not replace the key of an account already signed in.
    let pendingKey: String
}

nonisolated struct RicaAccount: Sendable, Equatable {
    let email: String
    let name: String
}

/// The daily limit as Rica reports it. Token counts never appear here.
nonisolated struct RicaUsage: Sendable, Equatable {
    /// Percent of today's limit used (0 to 100).
    let percent: Double
    /// When today's limit resets.
    let resetsAt: Date
    /// True for accounts with no daily limit.
    let exempt: Bool
    let approxMessagesLeft: Int?
}

nonisolated enum RicaError: Error, LocalizedError, Sendable, Equatable {
    /// No sign-in, or Rica revoked it. Sign in again.
    case signedOut
    /// The user denied the sign-in in the browser.
    case denied
    /// The sign-in code ran out before it was approved.
    case expired
    /// This computer's clock is too far from Rica's (requests are signed with a timestamp).
    case clock(now: Int64?)
    case network(String)
    case server(status: Int, code: String, message: String)
    /// The credential store refused the value.
    case storage(String)

    var errorDescription: String? {
        switch self {
        case .signedOut: return "Not signed in to Rica. Run `anvil auth rica` to sign in."
        case .denied: return "The sign-in was denied in the browser."
        case .expired: return "The sign-in code expired before it was approved. Run `anvil auth rica` again."
        case .clock: return "This computer's clock is more than 5 minutes off from Rica's. Fix the time and try again."
        case .network(let m): return "Couldn't reach Rica: \(m)"
        case .server(let status, let code, let message): return "Rica answered \(status) (\(code)): \(message)"
        case .storage(let m): return m
        }
    }
}

/// Rica sign-in (device authorization with a device key) and the signed API calls that follow it.
///
/// The token and the device key are kept in the credential store (Keychain in the app, the CLI's own credentials
/// file elsewhere). Every call after sign-in is signed with the device key, so a copied token is useless on its own.
nonisolated enum Rica {
    private static let tokenKey = "ricaToken"
    private static let deviceKeyKey = "ricaDeviceKey"
    private static let emailKey = "ricaEmail"
    private static let nameKey = "ricaName"

    /// The message for any call made without a sign-in.
    static let signInMessage = "Sign in to Rica first: run `anvil auth rica` in a terminal, or use Settings › Provider in the app."
    static var signedOutError: BrainError { BrainError(status: 401, code: "signed_out", message: signInMessage) }

    /// The model is named "rica" on the server.
    static let model = "rica"

    static var isSignedIn: Bool {
        Keychain.get(tokenKey) != nil && Keychain.get(deviceKeyKey) != nil
    }

    /// The email and name of the signed-in account, from the last successful call that returned them.
    static var account: (email: String, name: String)? {
        guard isSignedIn, let email = Keychain.get(emailKey) else { return nil }
        return (email, Keychain.get(nameKey) ?? "")
    }

    /// How the chat client talks to Rica: signed requests, Rica's own error shape, and only the request fields
    /// the API documents (no reasoning effort, no stream options).
    static var endpoint: OpenAIClient.Endpoint {
        var e = OpenAIClient.Endpoint()
        e.chatPath = "chat/completions"
        e.sendsEffort = false
        e.streamUsage = false
        e.flatErrors = true
        e.sign = { request in Rica.sign(&request) }
        return e
    }

    // MARK: Sign-in

    /// Starts a sign-in: makes a device key and asks Rica for a code. Nothing is stored until the sign-in is approved.
    /// `client` names this computer in Rica's list of sign-ins (80 characters at most).
    static func startSignIn(client: String) async throws -> RicaDeviceStart {
        let key = P256.Signing.PrivateKey()
        let pending = key.rawRepresentation.base64EncodedString()
        let (status, body, http) = try await send("POST", "device", json: ["jwk": jwk(for: key), "client": String(client.prefix(80))], signed: false)
        guard (200..<300).contains(status), let b = body else { throw failure(status, body, http) }
        guard let deviceCode = b["device_code"]?.string, let userCode = b["user_code"]?.string, let uri = b["verification_uri"]?.string else {
            throw RicaError.server(status: status, code: "bad_response", message: "the sign-in reply was missing fields")
        }
        return RicaDeviceStart(deviceCode: deviceCode, userCode: userCode, verificationURI: uri,
                               verificationURIComplete: b["verification_uri_complete"]?.string,
                               interval: max(1, b["interval"]?.int ?? 5), expiresIn: b["expires_in"]?.int ?? 600,
                               pendingKey: pending)
    }

    /// Polls until the user approves, denies, or the code expires, then stores the token with the start's device key.
    /// Honours the interval, adds 5 s on `slow_down`, and stops when the task is cancelled. `onTick` gets the seconds
    /// left on the code after each poll. `pace` waits between polls (tests replace it).
    static func finishSignIn(_ start: RicaDeviceStart, onTick: @escaping @Sendable (Int) -> Void = { _ in },
                             pace: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) async throws -> RicaAccount {
        var interval = Double(max(1, start.interval))
        var left = start.expiresIn
        while true {
            try Task.checkCancellation()
            if left <= 0 { throw RicaError.expired }
            try await pace(interval)
            try Task.checkCancellation()
            left -= Int(interval)
            switch try await poll(start.deviceCode) {
            case .pending:
                onTick(max(0, left))
            case .slowDown:
                interval += 5
                onTick(max(0, left))
            case .approved(let token, let account):
                try store(token: token, account: account, deviceKey: start.pendingKey)
                return account
            }
        }
    }

    private enum PollResult {
        case pending, slowDown
        case approved(token: String, account: RicaAccount)
    }

    private static func poll(_ deviceCode: String) async throws -> PollResult {
        let (status, body, http) = try await send("POST", "token", json: ["device_code": deviceCode], signed: false)
        if (200..<300).contains(status), let b = body, let token = b["token"]?.string {
            return .approved(token: token, account: RicaAccount(email: b["email"]?.string ?? "", name: b["name"]?.string ?? ""))
        }
        switch body?["error"]?.string ?? "" {
        case "authorization_pending": return .pending
        case "slow_down": return .slowDown
        case "access_denied": throw RicaError.denied
        case "expired_token": throw RicaError.expired
        default: throw failure(status, body, http)
        }
    }

    private static func store(token: String, account: RicaAccount, deviceKey: String) throws {
        // The key first: a token without its key would be signed-in state that can never be used.
        guard Keychain.set(deviceKey, for: deviceKeyKey), Keychain.set(token, for: tokenKey) else {
            throw RicaError.storage("Couldn't save the Rica sign-in in the credential store.")
        }
        Keychain.set(account.email, for: emailKey)
        Keychain.set(account.name, for: nameKey)
    }

    // MARK: Account and usage

    /// The account behind the token. Refreshes the stored email and name.
    static func me() async throws -> RicaAccount {
        guard isSignedIn else { throw RicaError.signedOut }
        let (status, body, http) = try await send("GET", "me", signed: true)
        guard (200..<300).contains(status), let b = body else { throw failure(status, body, http) }
        let account = RicaAccount(email: b["email"]?.string ?? "", name: b["name"]?.string ?? "")
        Keychain.set(account.email, for: emailKey)
        Keychain.set(account.name, for: nameKey)
        return account
    }

    /// Today's usage against the daily limit.
    static func usage() async throws -> RicaUsage {
        guard isSignedIn else { throw RicaError.signedOut }
        let (status, body, http) = try await send("GET", "usage", signed: true)
        guard (200..<300).contains(status), let b = body else { throw failure(status, body, http) }
        return RicaUsage(percent: b["percent"]?.double ?? 0, resetsAt: b["resetsAt"]?.date ?? Date(),
                         exempt: b["exempt"]?.bool ?? false, approxMessagesLeft: b["approxMessagesLeft"]?.int)
    }

    /// Revokes this sign-in at Rica (best effort), then forgets it here even when the network call fails.
    static func signOut() async {
        if isSignedIn { _ = try? await send("POST", "logout", signed: true) }
        clearLocal()
    }

    /// Forgets the token, the device key, and the account details on this computer.
    static func clearLocal() {
        for key in [tokenKey, deviceKeyKey, emailKey, nameKey] { Keychain.set(nil, for: key) }
    }

    // MARK: Request signing

    /// Adds the Authorization, X-Anvil-Ts and X-Anvil-Sig headers to a request. Without a sign-in it does nothing,
    /// and Rica answers 401.
    static func sign(_ request: inout URLRequest) {
        guard let token = Keychain.get(tokenKey), let key = deviceKey(), let url = request.url else { return }
        let headers = signedHeaders(method: request.httpMethod ?? "GET", url: url, body: request.httpBody ?? Data(),
                                    key: key, token: token, now: Date())
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    }

    /// The headers for one signed request. Split out so the tests can check them against a known key.
    static func signedHeaders(method: String, url: URL, body: Data, key: P256.Signing.PrivateKey, token: String, now: Date) -> [String: String] {
        let ts = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let text = canonicalString(method: method, pathAndQuery: pathAndQuery(url), timestamp: ts, body: body)
        // CryptoKit (and swift-crypto) hash the message with SHA-256 themselves.
        let signature = (try? key.signature(for: Data(text.utf8)))?.rawRepresentation ?? Data()
        return ["Authorization": "Bearer \(token)", "X-Anvil-Ts": String(ts), "X-Anvil-Sig": b64url(signature)]
    }

    /// The string the device key signs: version, method, path and query as sent, timestamp, and the body's SHA-256.
    static func canonicalString(method: String, pathAndQuery: String, timestamp: Int64, body: Data) -> String {
        "anvil-v1\n\(method)\n\(pathAndQuery)\n\(timestamp)\n\(b64url(Data(SHA256.hash(data: body))))"
    }

    /// The path and query in the form they are sent (percent-encoded), e.g. "/api/anvil/usage" or "/x?a=%20b".
    static func pathAndQuery(_ url: URL) -> String {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.path }
        var s = parts.percentEncodedPath
        if let q = parts.percentEncodedQuery { s += "?" + q }
        return s
    }

    static func deviceKey() -> P256.Signing.PrivateKey? {
        guard let s = Keychain.get(deviceKeyKey), let raw = Data(base64Encoded: s) else { return nil }
        return try? P256.Signing.PrivateKey(rawRepresentation: raw)
    }

    /// The public half as a JWK: x and y are the 32-byte coordinates of the uncompressed point (its 0x04 prefix dropped).
    static func jwk(for key: P256.Signing.PrivateKey) -> [String: String] {
        let point = [UInt8](key.publicKey.x963Representation)
        return ["kty": "EC", "crv": "P-256",
                "x": b64url(Data(point[1..<33])), "y": b64url(Data(point[33..<65]))]
    }

    /// Base64url without padding.
    static func b64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: Transport

    /// One call to the API. Network failures become RicaError.network; the reply comes back whatever its status.
    private static func send(_ method: String, _ path: String, json: [String: Any]? = nil, signed: Bool) async throws -> (status: Int, body: JSON?, http: HTTPURLResponse) {
        var request = URLRequest(url: RicaConfig.apiURL.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = 30
        request.setValue("\(AppInfo.name)/\(AppInfo.version)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        if signed { sign(&request) }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw RicaError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw RicaError.network("no HTTP reply") }
        return (http.statusCode, JSON.parse(String(decoding: data, as: UTF8.self)), http)
    }

    /// The error for a failed call. A 401 with `signed_out` forgets the local sign-in.
    private static func failure(_ status: Int, _ body: JSON?, _ http: HTTPURLResponse) -> RicaError {
        let code = body?["error"]?.string ?? "http_\(status)"
        let message = body?["message"]?.string ?? "no details"
        if status == 401 {
            if code == "signed_out" {
                clearLocal()
                return .signedOut
            }
            if code == "clock" {
                return .clock(now: body?["now"]?.double.map { Int64($0) })
            }
        }
        return .server(status: status, code: code, message: message)
    }

    // MARK: Chat errors

    /// Turns a chat error from Rica into the message the user sees. Used by Brain, so every surface shows the same text.
    static func brainError(_ e: BrainError) -> BrainError {
        switch e.code {
        case "signed_out":
            clearLocal()
            return signedOutError
        case "daily_limit":
            let when = e.retryAfter.map { Date().addingTimeInterval($0) }
            let at = when.map { Self.clockFormatter.string(from: $0) }
            let message = at.map { "You've reached today's Rica limit. It resets at \($0) (local time)." }
                ?? "You've reached today's Rica limit. It resets tomorrow."
            return BrainError(status: 429, code: "daily_limit", message: message, retryAfter: e.retryAfter)
        case "rate_limited", "too_many_streams":
            return BrainError(status: 429, code: e.code, message: "The provider is rate limiting (HTTP 429). \(e.message)", retryAfter: e.retryAfter)
        case "suspended":
            return BrainError(status: e.status, code: e.code, message: "Your Rica account is suspended. Check Rica's settings.")
        case "unavailable":
            return BrainError(status: e.status, code: e.code, message: "Rica is unavailable for Anvil right now. Try again later.")
        case "too_long":
            return BrainError(status: 413, code: "too_long", message: "This conversation is over Rica's size limit. Run /compact, or start a new session.")
        case "signature":
            return BrainError(status: e.status, code: e.code, message: "Rica didn't accept this sign-in (the request signature failed). Sign in again: `anvil auth rica`.")
        case "clock":
            return BrainError(status: e.status, code: e.code, message: "This computer's clock is more than 5 minutes off from Rica's. Fix the time and try again.")
        default:
            return e
        }
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        f.timeZone = .current
        return f
    }()
}

nonisolated extension JSON {
    /// A timestamp given as ISO 8601 text, or as a number of seconds or milliseconds since 1970 (Rica sends one of these).
    var date: Date? {
        switch self {
        case .string(let s):
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = fractional.date(from: s) { return d }
            return ISO8601DateFormatter().date(from: s)
        case .number(let n):
            return Date(timeIntervalSince1970: n > 1e11 ? n / 1000 : n)
        default:
            return nil
        }
    }
}
