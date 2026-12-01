import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import AnvilCore

/// Rica's sign-in, request signing and error mapping. The network tests run against a local mock server (python3),
/// never the production Rica server: RicaConfig reads ANVIL_RICA_URL, which these tests point at 127.0.0.1.
final class RicaTests: XCTestCase {
    private var tmp: URL!
    private var servers: [Process] = []

    override func setUp() {
        super.setUp()
        Rica.clearLocal()
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rica-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for s in servers where s.isRunning { s.terminate() }
        servers = []
        Self.setEnv("ANVIL_RICA_URL", nil)
        Rica.clearLocal()
        try? FileManager.default.removeItem(at: tmp)
        super.tearDown()
    }

    // MARK: Mock server

    /// One scripted reply: the HTTP status and the JSON body.
    private struct Scripted {
        let status: Int
        let body: [String: Any]
    }

    private struct Mock {
        let base: String
        let log: URL
    }

    /// Starts a stand-in for Rica. `script` maps an endpoint's last path part ("device", "token", "me", "usage",
    /// "logout") to its replies, in order; the last one repeats. Every request is logged (method, path, headers, body).
    private func startMock(_ script: [String: [Scripted]]) async throws -> Mock {
        let port = Int.random(in: 20000...40000)
        let log = tmp.appendingPathComponent("requests.jsonl")
        let scriptFile = tmp.appendingPathComponent("server.py")
        try #"""
        import json, sys
        from http.server import BaseHTTPRequestHandler, HTTPServer
        script = json.loads(sys.argv[2])
        LOG = sys.argv[3]
        hits = {}
        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass
            def reply(self, status, body):
                data = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            def handle_call(self, method, body):
                with open(LOG, "a") as f:
                    f.write(json.dumps({"method": method, "path": self.path,
                                        "headers": {k.lower(): v for k, v in self.headers.items()}, "body": body}) + "\n")
                name = self.path.rstrip("/").split("/")[-1]
                seq = script.get(name)
                if not seq:
                    return self.reply(404, {"error": "not_found", "message": "no script for " + name})
                i = min(hits.get(name, 0), len(seq) - 1)
                hits[name] = hits.get(name, 0) + 1
                self.reply(seq[i]["status"], seq[i]["body"])
            def do_GET(self):
                self.handle_call("GET", "")
            def do_POST(self):
                n = int(self.headers.get("Content-Length", 0) or 0)
                self.handle_call("POST", self.rfile.read(n).decode("utf-8", "replace"))
        HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
        """#.write(to: scriptFile, atomically: true, encoding: .utf8)

        let encoded = script.mapValues { replies in replies.map { ["status": $0.status, "body": $0.body] } }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: encoded), as: UTF8.self)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", scriptFile.path, "\(port)", json, log.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        servers.append(p)

        let base = "http://127.0.0.1:\(port)"
        Self.setEnv("ANVIL_RICA_URL", base)
        // Wait until the server answers (any answer will do).
        for _ in 0..<100 {
            if (try? await URLSession.shared.data(from: URL(string: base + "/ping")!)) != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        return Mock(base: base, log: log)
    }

    /// The logged requests to the Rica API, oldest first.
    private func apiRequests(_ m: Mock) -> [[String: Any]] {
        let text = (try? String(contentsOf: m.log, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { line -> [String: Any]? in
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let path = obj["path"] as? String, path.hasPrefix("/api/anvil/") else { return nil }
            return obj
        }
    }

    /// A signed-in state with a fresh device key, for tests that skip the sign-in flow.
    private func signInLocally(token: String = "tok-123") -> P256.Signing.PrivateKey {
        let key = P256.Signing.PrivateKey()
        Keychain.set(token, for: "ricaToken")
        Keychain.set(key.rawRepresentation.base64EncodedString(), for: "ricaDeviceKey")
        return key
    }

    // MARK: Signing

    func testSignedHeadersVerifyAgainstTheDeviceKey() throws {
        let key = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))
        let url = URL(string: "https://chat.example.test/api/anvil/usage?since=a%20b")!
        let now = Date(timeIntervalSince1970: 1_800_000_000.123)
        let headers = Rica.signedHeaders(method: "GET", url: url, body: Data(), key: key, token: "tok", now: now)

        XCTAssertEqual(headers["Authorization"], "Bearer tok")
        XCTAssertEqual(headers["X-Anvil-Ts"], "1800000000123")
        // The body hash of zero bytes is the well-known SHA-256 of nothing, base64url.
        let expected = "anvil-v1\nGET\n/api/anvil/usage?since=a%20b\n1800000000123\n47DEQpj8HBSa-_TImW-5JCeuQeRkm5NMpJWZG3hSuFU"
        XCTAssertEqual(Rica.canonicalString(method: "GET", pathAndQuery: "/api/anvil/usage?since=a%20b", timestamp: 1_800_000_000_123, body: Data()), expected)
        let sig = try P256.Signing.ECDSASignature(rawRepresentation: unb64url(headers["X-Anvil-Sig"] ?? ""))
        XCTAssertTrue(key.publicKey.isValidSignature(sig, for: Data(expected.utf8)))
        XCTAssertEqual(sig.rawRepresentation.count, 64)
    }

    func testPostBodyIsHashedInTheCanonicalString() throws {
        let key = P256.Signing.PrivateKey()
        let url = URL(string: "https://chat.example.test/api/anvil/token")!
        let body = Data(#"{"device_code":"abc"}"#.utf8)
        let headers = Rica.signedHeaders(method: "POST", url: url, body: body, key: key, token: "t", now: Date())
        let ts = try XCTUnwrap(Int64(headers["X-Anvil-Ts"] ?? ""))
        let bodyHash = Rica.b64url(Data(SHA256.hash(data: body)))
        let expected = "anvil-v1\nPOST\n/api/anvil/token\n\(ts)\n\(bodyHash)"
        XCTAssertEqual(Rica.canonicalString(method: "POST", pathAndQuery: "/api/anvil/token", timestamp: ts, body: body), expected)
        let sig = try P256.Signing.ECDSASignature(rawRepresentation: unb64url(headers["X-Anvil-Sig"] ?? ""))
        XCTAssertTrue(key.publicKey.isValidSignature(sig, for: Data(expected.utf8)))
        // A different body must not verify.
        XCTAssertFalse(key.publicKey.isValidSignature(sig, for: Data(Rica.canonicalString(method: "POST", pathAndQuery: "/api/anvil/token", timestamp: ts, body: Data("x".utf8)).utf8)))
    }

    func testSignHeadersOnlyWhenSignedIn() throws {
        var bare = URLRequest(url: URL(string: "https://chat.example.test/api/anvil/me")!)
        Rica.sign(&bare)
        XCTAssertNil(bare.value(forHTTPHeaderField: "Authorization"), "no sign-in, nothing to sign with")

        let key = signInLocally(token: "tok-9")
        var signed = URLRequest(url: URL(string: "https://chat.example.test/api/anvil/me")!)
        Rica.sign(&signed)
        XCTAssertEqual(signed.value(forHTTPHeaderField: "Authorization"), "Bearer tok-9")
        XCTAssertNotNil(signed.value(forHTTPHeaderField: "X-Anvil-Ts"))
        try assertSignature(signed, method: "GET", key: key.publicKey)
    }

    func testChatRequestIsSignedLastOverItsBody() throws {
        let key = signInLocally(token: "chat-token")
        let client = OpenAIClient(baseURL: URL(string: "https://chat.example.test/api/anvil")!, apiKey: "", endpoint: Rica.endpoint)
        let req = try client.request([ChatMessage.user("hello")], model: "rica", sendImages: false, effort: "high", stop: ["x"], maxTokens: 8, stream: false)
        XCTAssertEqual(req.url?.path, "/api/anvil/chat/completions")
        XCTAssertNil(String(decoding: req.httpBody ?? Data(), as: UTF8.self).range(of: "reasoning_effort"), "Rica gets only the fields its API lists")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer chat-token")
        try assertSignature(req, method: "POST", key: key.publicKey)
    }

    /// Checks X-Anvil-Sig against the canonical string rebuilt from the request as it will be sent.
    private func assertSignature(_ req: URLRequest, method: String, key: P256.Signing.PublicKey, file: StaticString = #filePath, line: UInt = #line) throws {
        try assertSignature(get: { req.value(forHTTPHeaderField: $0) }, method: method, path: Rica.pathAndQuery(req.url!), body: req.httpBody ?? Data(), key: key, file: file, line: line)
    }

    private func assertSignature(get: (String) -> String?, method: String, path: String, body: Data, key: P256.Signing.PublicKey,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let ts = try XCTUnwrap(Int64(get("X-Anvil-Ts") ?? ""), file: file, line: line)
        let text = Rica.canonicalString(method: method, pathAndQuery: path, timestamp: ts, body: body)
        let sig = try P256.Signing.ECDSASignature(rawRepresentation: unb64url(get("X-Anvil-Sig") ?? ""))
        XCTAssertTrue(key.isValidSignature(sig, for: Data(text.utf8)), "signature does not match: \(text)", file: file, line: line)
    }

    /// Reverses Rica.b64url (which drops the padding).
    private func unb64url(_ s: String) -> Data {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t) ?? Data()
    }

    // MARK: Device key

    func testJWKCarriesTheTwoCoordinatesOfThePublicKey() throws {
        let key = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 9, count: 32))
        let jwk = Rica.jwk(for: key)
        XCTAssertEqual(jwk["kty"], "EC")
        XCTAssertEqual(jwk["crv"], "P-256")
        let x = try XCTUnwrap(jwk["x"]), y = try XCTUnwrap(jwk["y"])
        XCTAssertEqual(x.count, 43)
        XCTAssertEqual(y.count, 43)
        XCTAssertFalse(x.contains("=") || x.contains("+") || x.contains("/"), "base64url without padding")
        let rebuilt = Data([0x04]) + unb64url(x) + unb64url(y)
        XCTAssertEqual(rebuilt, key.publicKey.x963Representation)
        let back = try P256.Signing.PublicKey(x963Representation: rebuilt)
        XCTAssertEqual(back.rawRepresentation, key.publicKey.rawRepresentation)
    }

    // MARK: Device flow against the mock

    /// Records the waits between polls, so the tests don't sleep for real.
    private final class Pauses: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []
        func add(_ v: Double) { lock.withLock { values.append(v) } }
        var all: [Double] { lock.withLock { values } }
    }

    private func deviceReply(interval: Int = 1) -> Scripted {
        Scripted(status: 200, body: ["device_code": "dev-1", "user_code": "WDJB-MJHT",
                                     "verification_uri": "https://chat.example.test/anvil/link",
                                     "verification_uri_complete": "https://chat.example.test/anvil/link?code=WDJB-MJHT",
                                     "interval": interval, "expires_in": 600])
    }

    func testPendingThenSlowDownThenApprovedStoresTheToken() async throws {
        let m = try await startMock([
            "device": [deviceReply()],
            "token": [
                Scripted(status: 400, body: ["error": "authorization_pending"]),
                Scripted(status: 400, body: ["error": "slow_down"]),
                Scripted(status: 200, body: ["token": "rica-token-1", "email": "ada@example.test", "name": "Ada"]),
            ],
        ])
        let start = try await Rica.startSignIn(client: "Anvil CLI on test-host")
        XCTAssertEqual(start.userCode, "WDJB-MJHT")
        XCTAssertEqual(start.interval, 1)
        XCTAssertFalse(Rica.isSignedIn, "nothing is stored before the sign-in is approved")

        let pauses = Pauses()
        let account = try await Rica.finishSignIn(start, pace: { pauses.add($0) })

        XCTAssertEqual(account, RicaAccount(email: "ada@example.test", name: "Ada"))
        XCTAssertEqual(pauses.all, [1, 1, 6], "each poll waits the interval; slow_down adds 5 s")
        XCTAssertTrue(Rica.isSignedIn)
        XCTAssertEqual(Rica.account?.email, "ada@example.test")
        XCTAssertEqual(Keychain.get("ricaToken"), "rica-token-1")
        XCTAssertEqual(Keychain.get("ricaDeviceKey"), start.pendingKey, "the token is stored with the key the sign-in started with")

        // The device request carried the public key the stored private key matches.
        let device = try XCTUnwrap(apiRequests(m).first { ($0["path"] as? String) == "/api/anvil/device" })
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(((device["body"] as? String) ?? "").utf8)) as? [String: Any])
        XCTAssertEqual(body["client"] as? String, "Anvil CLI on test-host")
        let sentJWK = try XCTUnwrap(body["jwk"] as? [String: String])
        let pending = try P256.Signing.PrivateKey(rawRepresentation: XCTUnwrap(Data(base64Encoded: start.pendingKey)))
        XCTAssertEqual(sentJWK, Rica.jwk(for: pending))
    }

    func testDeniedStoresNothing() async throws {
        _ = try await startMock([
            "device": [deviceReply()],
            "token": [Scripted(status: 400, body: ["error": "authorization_pending"]), Scripted(status: 400, body: ["error": "access_denied"])],
        ])
        let start = try await Rica.startSignIn(client: "t")
        do {
            _ = try await Rica.finishSignIn(start, pace: { _ in })
            XCTFail("expected denied")
        } catch let e as RicaError {
            XCTAssertEqual(e, .denied)
        }
        XCTAssertFalse(Rica.isSignedIn)
        XCTAssertNil(Keychain.get("ricaToken"))
        XCTAssertNil(Keychain.get("ricaDeviceKey"))
    }

    func testExpiredTokenStoresNothing() async throws {
        _ = try await startMock(["device": [deviceReply()], "token": [Scripted(status: 400, body: ["error": "expired_token"])]])
        let start = try await Rica.startSignIn(client: "t")
        do {
            _ = try await Rica.finishSignIn(start, pace: { _ in })
            XCTFail("expected expired")
        } catch let e as RicaError {
            XCTAssertEqual(e, .expired)
        }
        XCTAssertFalse(Rica.isSignedIn)
    }

    func testCancelledWaitThrowsCancellation() async throws {
        _ = try await startMock(["device": [deviceReply()], "token": [Scripted(status: 400, body: ["error": "authorization_pending"])]])
        let start = try await Rica.startSignIn(client: "t")
        let task = Task { try await Rica.finishSignIn(start, pace: { _ in try await Task.sleep(for: .milliseconds(20)) }) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
            // expected
        }
        XCTAssertFalse(Rica.isSignedIn)
    }

    func testSignedRequestsVerifyEndToEnd() async throws {
        let key = signInLocally(token: "live-token")
        let m = try await startMock(["me": [Scripted(status: 200, body: ["email": "ada@example.test", "name": "Ada"])]])
        let account = try await Rica.me()
        XCTAssertEqual(account.email, "ada@example.test")
        XCTAssertEqual(Rica.account?.name, "Ada")

        let me = try XCTUnwrap(apiRequests(m).first { ($0["path"] as? String) == "/api/anvil/me" })
        let headers = (me["headers"] as? [String: String]) ?? [:]
        XCTAssertEqual(headers["authorization"], "Bearer live-token")
        try assertSignature(get: { headers[$0.lowercased()] }, method: "GET", path: "/api/anvil/me", body: Data(), key: key.publicKey)
    }

    func testSignedOutAnswerForgetsTheSignIn() async throws {
        _ = signInLocally()
        _ = try await startMock(["me": [Scripted(status: 401, body: ["error": "signed_out", "message": "sign in again"])]])
        do {
            _ = try await Rica.me()
            XCTFail("expected signedOut")
        } catch let e as RicaError {
            XCTAssertEqual(e, .signedOut)
        }
        XCTAssertFalse(Rica.isSignedIn)
    }

    func testClockAnswerIsReportedAsClock() async throws {
        _ = signInLocally()
        _ = try await startMock(["usage": [Scripted(status: 401, body: ["error": "clock", "now": 1_800_000_000_000])]])
        do {
            _ = try await Rica.usage()
            XCTFail("expected clock")
        } catch let e as RicaError {
            XCTAssertEqual(e, .clock(now: 1_800_000_000_000))
        }
        XCTAssertTrue(Rica.isSignedIn, "a clock problem is not a revoked sign-in")
    }

    func testUsageParsesPercentAndReset() async throws {
        _ = signInLocally()
        _ = try await startMock(["usage": [Scripted(status: 200, body: ["percent": 42, "resetsAt": "2026-12-02T00:00:00.000Z", "exempt": false, "approxMessagesLeft": 37])]])
        let u = try await Rica.usage()
        XCTAssertEqual(u.percent, 42)
        XCTAssertFalse(u.exempt)
        XCTAssertEqual(u.approxMessagesLeft, 37)
        XCTAssertEqual(u.resetsAt, ISO8601DateFormatter().date(from: "2026-12-02T00:00:00Z"))
    }

    func testSignOutForgetsEvenWhenTheNetworkFails() async {
        _ = signInLocally()
        Self.setEnv("ANVIL_RICA_URL", "http://127.0.0.1:1")   // nothing listens here: connection refused
        await Rica.signOut()
        XCTAssertFalse(Rica.isSignedIn)
        XCTAssertNil(Keychain.get("ricaDeviceKey"))
    }

    func testSignOutRevokesWhenItCan() async throws {
        _ = signInLocally()
        let m = try await startMock(["logout": [Scripted(status: 200, body: ["ok": true])]])
        await Rica.signOut()
        XCTAssertFalse(Rica.isSignedIn)
        XCTAssertTrue(apiRequests(m).contains { ($0["path"] as? String) == "/api/anvil/logout" })
    }

    // MARK: Errors from the chat endpoint

    private func flat(_ status: Int, _ json: String, retryAfter: String? = nil) -> BrainError {
        let http = retryAfter.flatMap { HTTPURLResponse(url: URL(string: "https://x.test")!, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": $0]) }
        return OpenAIClient.flatError(status: status, data: Data(json.utf8), http: http)
    }

    func testDailyLimitGivesTheResetTimeAndIsNotRetried() {
        let e = flat(429, #"{"error":"daily_limit","message":"limit","resetsAt":"2099-01-01T00:00:00.000Z"}"#)
        XCTAssertEqual(e.code, "daily_limit")
        let shown = Rica.brainError(e)
        XCTAssertTrue(shown.message.hasPrefix("You've reached today's Rica limit. It resets at "), shown.message)
        XCTAssertTrue(shown.message.hasSuffix("(local time)."), shown.message)
        XCTAssertEqual(HeadlessExit.classify(shown.message), .provider)
        XCTAssertFalse(Brain.retryable(e))
    }

    func testRateLimitKeepsTheServerMessageAndRetryTime() {
        let e = flat(429, #"{"error":"rate_limited","message":"Slow down a little.","retryAfter":12}"#)
        XCTAssertEqual(e.retryAfter, 12)
        let shown = Rica.brainError(e)
        XCTAssertTrue(shown.message.hasSuffix("Slow down a little."), shown.message)
        XCTAssertEqual(HeadlessExit.classify(shown.message), .provider)
        XCTAssertTrue(Brain.retryable(e), "a rate limit is worth another try")
    }

    func testRetryAfterHeaderWinsWhenThereIsNoResetTime() {
        let e = flat(429, #"{"error":"rate_limited","message":"x","retryAfter":12}"#, retryAfter: "3")
        XCTAssertEqual(e.retryAfter, 3)
    }

    func testResetTimeInTheBodyBeatsTheHeader() {
        // The header says 3 seconds; the body's reset time is years away. The message must use the body.
        let e = flat(429, #"{"error":"daily_limit","message":"limit","resetsAt":"2099-01-01T00:00:00.000Z"}"#, retryAfter: "3")
        XCTAssertGreaterThan(e.retryAfter ?? 0, 3 * 24 * 3600)
        let shown = Rica.brainError(e).message
        let expectedClock = ({ () -> String in let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: ISO8601DateFormatter().date(from: "2099-01-01T00:00:00Z")!) })()
        XCTAssertTrue(shown.contains("resets at \(expectedClock) "), shown)
    }

    func testSignedOutMapsToTheSignInMessageAndExitsTwo() {
        let e = flat(401, #"{"error":"signed_out","message":"gone"}"#)
        let shown = Rica.brainError(e)
        XCTAssertEqual(shown.code, "signed_out")
        XCTAssertEqual(shown.message, Rica.signInMessage)
        XCTAssertEqual(HeadlessExit.classify(shown.message), .config)
        let reason = HeadlessExit.reason(ok: false, interrupted: false, timedOut: false, failure: .config, steps: 0, maxSteps: 80,
                                         costLimit: 0, spent: 0, missing: [])
        XCTAssertEqual(HeadlessExit.code(reason: reason), ExitCode.usage)
    }

    func testLimitsExitThree() {
        let reason = HeadlessExit.reason(ok: false, interrupted: false, timedOut: false, failure: .provider, steps: 0, maxSteps: 80,
                                         costLimit: 0, spent: 0, missing: [])
        XCTAssertEqual(HeadlessExit.code(reason: reason), ExitCode.provider)
    }

    func testTooLongIsNotRetried() {
        let e = flat(413, #"{"error":"too_long","message":"big"}"#)
        XCTAssertEqual(Rica.brainError(e).code, "too_long")
        XCTAssertFalse(Brain.retryable(e))
    }

    // MARK: Usage line

    func testUsageLineReadsLikeTheSpec() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let u = RicaUsage(percent: 41.6, resetsAt: now.addingTimeInterval(5 * 3600 + 600), exempt: false, approxMessagesLeft: nil)
        let line = AuthCommand.usageLine(u, now: now)
        XCTAssertTrue(line.hasPrefix("42% of today's limit used, resets "), line)
        XCTAssertTrue(line.hasSuffix("(in 5 h)."), line)
        let exempt = RicaUsage(percent: 0, resetsAt: now, exempt: true, approxMessagesLeft: nil)
        XCTAssertEqual(AuthCommand.usageLine(exempt, now: now), "This account has no daily limit.")
    }

    // MARK: Router

    func testAuthRouterUsageErrors() async {
        let unknown = await CLIRouter.run(["auth", "frobnicate"])
        XCTAssertEqual(unknown, ExitCode.usage)
        let bare = await CLIRouter.run(["auth"])
        XCTAssertEqual(bare, ExitCode.usage)
        let badOption = await CLIRouter.run(["auth", "rica", "--bogus"])
        XCTAssertEqual(badOption, ExitCode.usage)
        let help = await CLIRouter.run(["help", "auth"])
        XCTAssertEqual(help, ExitCode.done)
    }

    func testAuthStatusAndLogoutWhenSignedOut() async {
        let status = await CLIRouter.run(["auth", "status"])
        XCTAssertEqual(status, ExitCode.usage, "not signed in is a configuration problem (exit 2)")
        let logout = await CLIRouter.run(["auth", "logout"])
        XCTAssertEqual(logout, ExitCode.done)
    }

    func testAuthRicaExitCodesForDeniedAndUnreachable() async throws {
        _ = try await startMock([
            "device": [deviceReply()],
            "token": [Scripted(status: 400, body: ["error": "access_denied"])],
        ])
        let denied = await CLIRouter.run(["auth", "rica", "--no-browser"])
        XCTAssertEqual(denied, ExitCode.notDone)
        XCTAssertFalse(Rica.isSignedIn)

        Self.setEnv("ANVIL_RICA_URL", "http://127.0.0.1:1")
        let unreachable = await CLIRouter.run(["auth", "rica", "--no-browser"])
        XCTAssertEqual(unreachable, ExitCode.provider)
    }

    // MARK: Providers and defaults

    func testRicaRoutesToItsProvider() {
        XCTAssertEqual(Providers.provider(for: "rica"), .rica)
        XCTAssertEqual(Provider.rica.label, "Rica")
        XCTAssertEqual(Providers.ricaModels, ["rica"])
        XCTAssertTrue(ProviderSpec.reserved.contains("rica"))
        XCTAssertTrue(ProviderSpec.reserved.contains("heurica"))
        XCTAssertEqual(AppSettings.defaultModel, "rica")
        XCTAssertEqual(Providers.provider(for: "glm-5.3-flash"), .experiential, "other routes are unchanged")
        XCTAssertTrue(Providers.seesImages("rica"), "Rica reads pasted images itself")
        XCTAssertFalse(Providers.seesImages("glm-5.3-flash-uncensored"))
    }

    func testBaseURLHonoursTheEnvironment() {
        let previous = ProcessInfo.processInfo.environment["ANVIL_RICA_URL"]
        defer { Self.setEnv("ANVIL_RICA_URL", previous) }
        Self.setEnv("ANVIL_RICA_URL", nil)
        XCTAssertEqual(RicaConfig.baseURL, "https://chat.heurica.dev")
        Self.setEnv("ANVIL_RICA_URL", "http://localhost:3000/")
        XCTAssertEqual(RicaConfig.baseURL, "http://localhost:3000")
        XCTAssertEqual(RicaConfig.apiURL.absoluteString, "http://localhost:3000/api/anvil")
    }

    /// setenv/unsetenv, which Windows spells _putenv_s (an empty value removes the variable there).
    static func setEnv(_ name: String, _ value: String?) {
        #if os(Windows)
        _ = _putenv_s(name, value ?? "")
        #else
        if let value { setenv(name, value, 1) } else { unsetenv(name) }
        #endif
    }
}
