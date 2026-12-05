import Foundation
import Testing
import TavoKit
import TavoTestSupport

/// Everything here is checked against what a local server actually received.
@Suite("HTTP execution")
struct HTTPExecutorTests {
    let executor: HTTPExecutor = {
        var executor = HTTPExecutor()
        executor.idleTimeout = 5
        executor.totalTimeout = 10
        return executor
    }()

    // MARK: Request line, headers and body

    struct QueryCase: Sendable, CustomTestStringConvertible {
        let rows: [KeyValue]
        let expectedTarget: String
        var testDescription: String { expectedTarget }
    }

    @Test("Query rows are sent in order, encoded once", arguments: [
        QueryCase(rows: [KeyValue(name: "q", value: "hello world")], expectedTarget: "/search?q=hello%20world"),
        QueryCase(rows: [KeyValue(name: "a", value: "1"), KeyValue(name: "a", value: "2")], expectedTarget: "/search?a=1&a=2"),
        QueryCase(rows: [KeyValue(name: "empty", value: "")], expectedTarget: "/search?empty="),
        QueryCase(rows: [KeyValue(name: "off", value: "x", enabled: false), KeyValue(name: "b", value: "2")], expectedTarget: "/search?b=2"),
        QueryCase(rows: [KeyValue(name: "v", value: "100%")], expectedTarget: "/search?v=100%25"),
        QueryCase(rows: [KeyValue(name: "v", value: "%41%2F")], expectedTarget: "/search?v=%41%2F"),
        QueryCase(rows: [KeyValue(name: "v", value: "a&b=c")], expectedTarget: "/search?v=a%26b=c"),
        QueryCase(rows: [KeyValue(name: "k=", value: "v")], expectedTarget: "/search?k%3D=v"),
        QueryCase(rows: [KeyValue(name: "v", value: "café")], expectedTarget: "/search?v=caf%C3%A9"),
        QueryCase(rows: [KeyValue(name: "v", value: "#frag")], expectedTarget: "/search?v=%23frag"),
        QueryCase(rows: [KeyValue(name: "filter[status]", value: "open")], expectedTarget: "/search?filter%5Bstatus%5D=open"),
        QueryCase(rows: [KeyValue(name: "v", value: "a+b")], expectedTarget: "/search?v=a+b"),
    ])
    func queryEncoding(_ testCase: QueryCase) async throws {
        let server = try await CaptureServer()
        let execution = await executor.execute(HTTPRequest(url: server.baseURL + "/search", query: testCase.rows))
        #expect(execution.response?.statusCode == 200)
        #expect(server.requests.map(\.target) == [testCase.expectedTarget])
    }

    @Test func queryInTheURLIsKeptAndFragmentIsNotSent() async throws {
        let server = try await CaptureServer()
        let request = HTTPRequest(url: server.baseURL + "/a b/c?x=1#section", query: [KeyValue(name: "y", value: "2")])
        _ = await executor.execute(request)
        #expect(server.requests.map(\.target) == ["/a%20b/c?x=1&y=2"])
    }

    @Test func methodHeadersAndBodyArriveAsConfigured() async throws {
        let server = try await CaptureServer()
        let json = #"{"name":"Ada","tags":["x"]}"#
        let request = HTTPRequest(
            method: "PATCH", url: server.baseURL + "/users/1",
            headers: [KeyValue(name: "Authorization", value: "Bearer test-token"), KeyValue(name: "X-Disabled", value: "1", enabled: false)],
            body: .text(json, contentType: "application/json")
        )
        let execution = await executor.execute(request)

        let received = try #require(server.requests.first)
        #expect(received.method == "PATCH")
        #expect(received.body == Data(json.utf8))
        #expect(received.values("Content-Type") == ["application/json"])
        #expect(received.values("Authorization") == ["Bearer test-token"])
        #expect(received.values("X-Disabled").isEmpty)
        #expect(received.values("User-Agent") == ["Tavo/\(tavoVersion)"])
        #expect(execution.warnings.isEmpty)
    }

    @Test func customMethodWithBody() async throws {
        let server = try await CaptureServer()
        _ = await executor.execute(HTTPRequest(method: "PURGE", url: server.baseURL + "/cache", body: .text("all", contentType: "text/plain")))
        #expect(server.requests.map(\.method) == ["PURGE"])
        #expect(server.requests.first?.body == Data("all".utf8))
    }

    @Test func contentTypeHeaderWinsOverBodyTypeWithWarning() async throws {
        let server = try await CaptureServer()
        let request = HTTPRequest(
            method: "POST", url: server.baseURL + "/",
            headers: [KeyValue(name: "content-type", value: "application/vnd.api+json")],
            body: .text("{}", contentType: "application/json")
        )
        let execution = await executor.execute(request)
        #expect(server.requests.first?.values("Content-Type") == ["application/vnd.api+json"])
        #expect(execution.warnings.count == 1)
    }

    @Test func repeatedListHeaderIsSentAsOneLineWithWarning() async throws {
        let server = try await CaptureServer()
        let request = HTTPRequest(url: server.baseURL + "/", headers: [
            KeyValue(name: "X-Tag", value: "a"), KeyValue(name: "X-Other", value: "o"), KeyValue(name: "x-tag", value: "b"),
            KeyValue(name: "Cookie", value: "s=1"), KeyValue(name: "Cookie", value: "t=2"),
        ])
        let execution = await executor.execute(request)
        let received = try #require(server.requests.first)
        #expect(received.values("X-Tag") == ["a, b"])
        #expect(received.values("Cookie") == ["s=1; t=2"])
        #expect(execution.warnings.count == 2)
    }

    @Test func userAgentCanBeReplaced() async throws {
        let server = try await CaptureServer()
        _ = await executor.execute(HTTPRequest(url: server.baseURL + "/", headers: [KeyValue(name: "User-Agent", value: "probe/1")]))
        #expect(server.requests.first?.values("User-Agent") == ["probe/1"])
    }

    /// Documents what URLSession adds on its own. If an OS update changes this, update the HTTP spec.
    @Test func transportAddsOnlyTheDocumentedHeaders() async throws {
        let server = try await CaptureServer()
        let execution = await executor.execute(HTTPRequest(url: server.baseURL + "/"))
        let names = Set(try #require(server.requests.first).headers.map { $0.name.lowercased() })
        #expect(names == ["host", "accept", "accept-language", "accept-encoding", "connection", "user-agent"])
        // URLSession's own report of the sent headers matches what arrived.
        #expect(Set(execution.metrics?.sentHeaders.map { $0.name.lowercased() } ?? []) == names)
    }

    /// Documents how URLSession treats fields Apple calls reserved.
    @Test func reservedHeaderBehavior() async throws {
        let server = try await CaptureServer()
        let request = HTTPRequest(method: "POST", url: server.baseURL + "/", headers: [
            KeyValue(name: "Host", value: "api.example.test"),
            KeyValue(name: "Connection", value: "close"),
            KeyValue(name: "Proxy-Authorization", value: "Basic dGVzdA=="),
            KeyValue(name: "Content-Length", value: "999"),
            KeyValue(name: "Transfer-Encoding", value: "chunked"),
        ], body: .text("abc", contentType: "text/plain"))
        _ = await executor.execute(request)
        let received = try #require(server.requests.first)
        #expect(received.values("Host") == ["api.example.test"])
        #expect(received.values("Connection") == ["close"])
        #expect(received.values("Proxy-Authorization") == ["Basic dGVzdA=="])
        #expect(received.values("Content-Length") == ["3"])
        #expect(received.values("Transfer-Encoding").isEmpty)
    }

    // MARK: Rejected before sending

    struct InvalidCase: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let make: @Sendable (String) -> HTTPRequest
    }

    @Test("Invalid requests are explained and never sent", arguments: [
        InvalidCase(testDescription: "method with a space") { HTTPRequest(method: "GET POST", url: $0) },
        InvalidCase(testDescription: "empty URL") { _ in HTTPRequest(url: " ") },
        InvalidCase(testDescription: "missing scheme") { _ in HTTPRequest(url: "localhost:8080/users") },
        InvalidCase(testDescription: "unsupported scheme") { _ in HTTPRequest(url: "ftp://127.0.0.1/file") },
        InvalidCase(testDescription: "credentials in URL") { HTTPRequest(url: $0.replacingOccurrences(of: "://", with: "://user:secret@")) },
        InvalidCase(testDescription: "line break in header") { HTTPRequest(url: $0, headers: [KeyValue(name: "X-A", value: "a\r\nX-Injected: 1")]) },
        InvalidCase(testDescription: "header value without name") { HTTPRequest(url: $0, headers: [KeyValue(name: "", value: "orphan")]) },
        InvalidCase(testDescription: "invalid header name") { HTTPRequest(url: $0, headers: [KeyValue(name: "X Bad", value: "1")]) },
        InvalidCase(testDescription: "repeated singleton header") {
            HTTPRequest(url: $0, headers: [KeyValue(name: "Authorization", value: "a"), KeyValue(name: "authorization", value: "b")])
        },
        InvalidCase(testDescription: "GET with body") { HTTPRequest(method: "GET", url: $0, body: .text("{}", contentType: "application/json")) },
    ])
    func invalidRequest(_ testCase: InvalidCase) async throws {
        let server = try await CaptureServer()
        let execution = await executor.execute(testCase.make(server.baseURL + "/"))
        #expect(execution.failure?.category == .invalidConfiguration)
        #expect(execution.failure?.message.isEmpty == false)
        #expect(server.requests.isEmpty)
    }

    /// Why GET bodies are rejected up front: URLSession itself refuses them.
    @Test func urlSessionRefusesGETWithBody() async throws {
        let server = try await CaptureServer()
        var request = URLRequest(url: URL(string: server.baseURL + "/")!)
        request.httpBody = Data("{}".utf8)
        await #expect(throws: URLError.self) { _ = try await URLSession(configuration: .ephemeral).data(for: request) }
        #expect(server.requests.isEmpty)
    }

    // MARK: Responses and failures

    @Test("HTTP error statuses are responses", arguments: [400, 404, 500, 503])
    func errorStatusIsAResponse(status: Int) async throws {
        let server = try await CaptureServer { _ in .text("problem", status: status) }
        let execution = await executor.execute(HTTPRequest(url: server.baseURL + "/"))
        let response = try #require(execution.response)
        #expect(response.statusCode == status)
        #expect(response.body == Data("problem".utf8))
        #expect(response.headerValue("content-type") == "text/plain; charset=utf-8")
    }

    // URLSession doesn't expose the phrase the server sent, so Tavo shows the registered one (RFC 9110 / IANA).
    @Test("Status codes are shown with their registered reason phrase", arguments: [
        (200, "OK"), (404, "Not Found"), (422, "Unprocessable Content"), (429, "Too Many Requests"), (299, ""),
    ])
    func reasonPhrase(status: Int, phrase: String) async throws {
        let server = try await CaptureServer { _ in .text("", status: status) }
        let execution = await executor.execute(HTTPRequest(url: server.baseURL + "/"))
        #expect(try #require(execution.response).standardReason == phrase)
    }

    @Test func bearerChallengeIsAnOrdinaryResponse() async throws {
        let server = try await CaptureServer { _ in .text("expired", status: 401, headers: [("WWW-Authenticate", #"Bearer error="invalid_token""#)]) }
        let response = try #require(await executor.execute(HTTPRequest(url: server.baseURL + "/")).response)
        #expect(response.statusCode == 401)
        #expect(response.body == Data("expired".utf8))
        #expect(server.requests.count == 1)
    }

    /// URLSession would resend these (a POST too) and could answer with ambient credentials.
    @Test("401 challenges are reported once, never resent", arguments: [#"Basic realm="test""#, #"Digest realm="test", nonce="n", qop="auth""#, "Negotiate", "NTLM"])
    func challengeIsNotResent(scheme: String) async throws {
        let server = try await CaptureServer { _ in .text("denied", status: 401, headers: [("WWW-Authenticate", scheme)]) }
        let execution = await executor.execute(HTTPRequest(method: "POST", url: server.baseURL + "/orders", body: .text("{}", contentType: "application/json")))
        let response = try #require(execution.response)
        #expect(response.statusCode == 401)
        #expect(response.headerValue("WWW-Authenticate") == scheme)
        #expect(response.bodyAvailable == false)
        #expect(server.requests.count == 1)
        #expect(server.requests.first?.values("Authorization").isEmpty == true)
        #expect(!execution.warnings.isEmpty)
    }

    @Test func refusedConnectionIsAConnectionFailure() async throws {
        let port = try await unusedLoopbackPort()
        let execution = await executor.execute(HTTPRequest(url: "http://127.0.0.1:\(port)/"))
        #expect(execution.failure?.category == .connection)
        #expect(execution.failure?.message.contains("127.0.0.1:\(port)") == true)
    }

    @Test func silentServerTimesOut() async throws {
        let server = try await CaptureServer { _ in .withheld }
        var executor = executor
        executor.idleTimeout = 0.5
        let execution = await executor.execute(HTTPRequest(url: server.baseURL + "/"))
        #expect(execution.failure?.category == .timeout)
    }

    @Test func cancellingTheTaskCancelsPromptly() async throws {
        let (arrivals, arrived) = AsyncStream.makeStream(of: Void.self)
        let server = try await CaptureServer { _ in
            arrived.yield()
            return .withheld
        }
        let task = Task { await executor.execute(HTTPRequest(url: server.baseURL + "/slow")) }
        var iterator = arrivals.makeAsyncIterator()
        _ = await iterator.next()

        let clock = ContinuousClock()
        let start = clock.now
        task.cancel()
        let execution = await task.value
        #expect(execution.failure?.category == .canceled)
        #expect(clock.now - start < .seconds(2))
    }

    @Test func untrustedCertificateFailsAsTLS() async throws {
        let server = try await CaptureServer(identity: try TestResources.selfSignedIdentity())
        let execution = await executor.execute(HTTPRequest(url: server.baseURL + "/"))
        #expect(execution.failure?.category == .tls)
        #expect(server.requests.isEmpty)
    }

    @Test func bodyBeyondTheLimitIsTruncatedAndLabelled() async throws {
        let server = try await CaptureServer { _ in Reply(body: Data(repeating: UInt8(ascii: "a"), count: 100_000)) }
        var executor = executor
        executor.maxBodyBytes = 1024
        let execution = await executor.execute(HTTPRequest(url: server.baseURL + "/big"))
        let response = try #require(execution.response)
        #expect(response.body.count == 1024)
        #expect(response.truncation?.limit == 1024)
        #expect(response.truncation?.expectedLength == 100_000)
    }

    @Test func bodyWithinTheLimitIsComplete() async throws {
        let server = try await CaptureServer { _ in Reply(body: Data(repeating: UInt8(ascii: "a"), count: 1024)) }
        var executor = executor
        executor.maxBodyBytes = 1024
        let response = try #require(await executor.execute(HTTPRequest(url: server.baseURL + "/")).response)
        #expect(response.body.count == 1024)
        #expect(response.truncation == nil)
    }

    @Test func responsesAreNeverServedFromCache() async throws {
        let server = try await CaptureServer { _ in .text("fresh", headers: [("Cache-Control", "max-age=3600"), ("ETag", "\"v1\"")]) }
        _ = await executor.execute(HTTPRequest(url: server.baseURL + "/cached"))
        _ = await executor.execute(HTTPRequest(url: server.baseURL + "/cached"))
        #expect(server.requests.count == 2)
        #expect(server.requests.allSatisfy { $0.values("If-None-Match").isEmpty && $0.values("Cache-Control").isEmpty })
    }

    @Test func metricsDescribeTheConnection() async throws {
        let server = try await CaptureServer()
        let execution = await executor.execute(HTTPRequest(url: server.baseURL + "/"))
        let metrics = try #require(execution.metrics)
        #expect(metrics.protocolName == "http/1.1")
        #expect(metrics.remoteAddress == "127.0.0.1:\(server.port)")
        #expect(metrics.tlsVersion == nil)
        #expect(metrics.timeToFirstByte != nil)
    }

    // MARK: Redirects

    @Test func sameOriginRedirectIsFollowedAndRecorded() async throws {
        let server = try await CaptureServer { $0.target == "/start" ? .redirect(to: "/end") : .text("done") }
        let execution = await executor.execute(HTTPRequest(
            url: server.baseURL + "/start", headers: [KeyValue(name: "Authorization", value: "Bearer test-token")]
        ))
        #expect(execution.response?.body == Data("done".utf8))
        #expect(execution.response?.url?.path() == "/end")
        #expect(execution.redirects.map(\.statusCode) == [302])
        #expect(server.requests.map { $0.values("Authorization") } == [["Bearer test-token"], ["Bearer test-token"]])
    }

    @Test func crossOriginRedirectDropsCredentials() async throws {
        let other = try await CaptureServer()
        let server = try await CaptureServer { _ in .redirect(to: other.baseURL + "/landing") }
        let execution = await executor.execute(HTTPRequest(url: server.baseURL + "/start", headers: [
            KeyValue(name: "Authorization", value: "Bearer test-token"),
            KeyValue(name: "X-Api-Key", value: "test-key"),
            KeyValue(name: "X-Trace", value: "keep"),
        ]))
        let received = try #require(other.requests.first)
        #expect(received.values("Authorization").isEmpty)
        #expect(received.values("X-Api-Key").isEmpty)
        #expect(received.values("X-Trace") == ["keep"])
        #expect(execution.redirects.first?.removedHeaders.map { $0.lowercased() } == ["authorization", "x-api-key"])
    }

    @Test func seeOtherAfterPostBecomesGetWithoutBody() async throws {
        let server = try await CaptureServer { $0.target == "/form" ? .redirect(to: "/result", status: 303) : .text("ok") }
        let execution = await executor.execute(HTTPRequest(method: "POST", url: server.baseURL + "/form", body: .text("a=1", contentType: "application/x-www-form-urlencoded")))
        #expect(server.requests.map(\.method) == ["POST", "GET"])
        #expect(server.requests.last?.body.isEmpty == true)
        #expect(execution.redirects.first?.method == "GET")
    }

    @Test func redirectLoopStopsAtTheLimit() async throws {
        let server = try await CaptureServer { _ in .redirect(to: "/loop") }
        var executor = executor
        executor.maxRedirects = 3
        let execution = await executor.execute(HTTPRequest(url: server.baseURL + "/loop"))
        #expect(execution.response?.statusCode == 302)
        #expect(execution.redirects.count == 3)
        #expect(server.requests.count == 4)
        #expect(execution.warnings.contains { $0.contains("3 redirects") })
    }

    @Test func cookiesFromResponsesAreNotReplayed() async throws {
        let server = try await CaptureServer {
            $0.target == "/login" ? .redirect(to: "/next", headers: [("Set-Cookie", "session=abc; Path=/")]) : .text("ok")
        }
        _ = await executor.execute(HTTPRequest(url: server.baseURL + "/login"))
        #expect(server.requests.count == 2)
        #expect(server.requests.last?.values("Cookie").isEmpty == true)
    }
}
