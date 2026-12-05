import Foundation
import Testing
import TavoKit
import TavoTestSupport

/// Substitution in request fields, checked against what actually arrives on the socket.
@Suite("Request resolution")
struct RequestResolutionTests {
    func context(_ values: [String: String], secrets: [String] = []) -> VariableContext {
        var definitions = values.sorted { $0.key < $1.key }.map { VariableDefinition(name: $0.key, value: .text($0.value), source: .collection) }
        definitions += secrets.map { VariableDefinition(name: $0, value: .secretText("s3cr3t\"\\"), source: .collection) }
        return VariableContext(definitions: definitions, dynamic: DynamicValues())
    }

    func send(_ request: HTTPRequest, _ context: VariableContext) async throws -> (RequestResolution, CapturedRequest) {
        let server = try await CaptureServer()
        defer { server.stop() }
        var request = request
        request.url = request.url.replacingOccurrences(of: "BASE", with: server.baseURL)
        let resolution = context.resolve(request) { _ in .missing }
        try #require(resolution.canSend, "\(resolution.problems)")
        _ = await HTTPExecutor().execute(resolution.request)
        return (resolution, try #require(server.requests.first))
    }

    @Test func aBaseURLIsInsertedAsIsAndPathValuesAreEncodedOnce() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let context = context(["base": server.baseURL + "/api", "id": "a b/c?d#e%zz", "done": "x%2Fy"])
        let resolution = context.resolve(HTTPRequest(url: "{{base}}/items/{{id}}/{{done}}")) { _ in .missing }
        _ = await HTTPExecutor().execute(resolution.request)
        #expect(try #require(server.requests.first).target == "/api/items/a%20b/c%3Fd%23e%25zz/x%2Fy")
    }

    @Test func queryValuesAreEncodedExactlyOnce() async throws {
        let (_, captured) = try await send(HTTPRequest(
            url: "BASE/search",
            query: [KeyValue(name: "q", value: "{{term}}"), KeyValue(name: "{{key}}", value: "1"), KeyValue(name: "off", value: "{{missing}}", enabled: false)]
        ), context(["term": "a&b=c ü 100%", "key": "k=v"]))
        #expect(captured.target == "/search?q=a%26b=c%20%C3%BC%20100%25&k%3Dv=1")
    }

    @Test func aDisabledRowNeverBlocksSending() {
        let resolution = context([:]).resolve(HTTPRequest(url: "http://x/", headers: [KeyValue(name: "X", value: "{{missing}}", enabled: false)])) { _ in .missing }
        #expect(resolution.canSend)
    }

    @Test func aLineBreakFromAVariableCannotInjectAHeader() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let resolution = context(["v": "ok\r\nX-Injected: 1"]).resolve(HTTPRequest(url: server.baseURL + "/", headers: [KeyValue(name: "X-Value", value: "{{v}}")])) { _ in .missing }
        let execution = await HTTPExecutor().execute(resolution.request)
        #expect(execution.failure?.category == .invalidConfiguration)
        #expect(server.requests.isEmpty)
    }

    @Test func jsonBodiesEscapeValuesInsideStringsOnly() async throws {
        let body = #"{"name": "{{name}}", "count": {{count}}, "token": "{{token}}"}"#
        let (resolution, captured) = try await send(
            HTTPRequest(method: "POST", url: "BASE/", body: .text(body, contentType: "application/json")),
            context(["name": "Ada \"the\" \\ first\nline", "count": "3"], secrets: ["token"])
        )
        let object = try #require(try JSONSerialization.jsonObject(with: captured.body) as? [String: Any])
        #expect(object["name"] as? String == "Ada \"the\" \\ first\nline")
        #expect(object["count"] as? Int == 3)
        #expect(object["token"] as? String == "s3cr3t\"\\")
        #expect(resolution.warnings.isEmpty)
        guard case .text(let shown, _) = resolution.display.body else { Issue.record("Expected a text body"); return }
        #expect(!shown.contains("s3cr3t"))
    }

    @Test func invalidJSONAfterSubstitutionIsAWarningNotAChange() async throws {
        let (resolution, captured) = try await send(
            HTTPRequest(method: "POST", url: "BASE/", body: .text(#"{"a": {{v}}}"#, contentType: "application/json")),
            context(["v": "not json"])
        )
        #expect(resolution.warnings == ["The body is not valid JSON after variable substitution."])
        #expect(String(decoding: captured.body, as: UTF8.self) == #"{"a": not json}"#)
    }

    @Test func textBodiesAreSubstitutedRaw() async throws {
        let (_, captured) = try await send(
            HTTPRequest(method: "POST", url: "BASE/", body: .text("say \"{{v}}\" \\{{literal}}", contentType: "text/plain")),
            context(["v": "a\"b"])
        )
        #expect(String(decoding: captured.body, as: UTF8.self) == "say \"a\"b\" {{literal}}")
    }

    /// VAR-01: the preview the user inspects is what is sent, for every observable field.
    @Test func thePreviewMatchesTheCapturedRequest() async throws {
        let request = HTTPRequest(
            method: "PUT", url: "BASE/users/{{id}}",
            query: [KeyValue(name: "v", value: "{{version}}")],
            headers: [KeyValue(name: "X-Trace", value: "{{$uuid}}"), KeyValue(name: "Accept", value: "{{accept}}")],
            body: .text(#"{"at": "{{$timestamp}}", "trace": "{{$uuid}}"}"#, contentType: "application/json")
        )
        let (resolution, captured) = try await send(request, context(["id": "42", "version": "2", "accept": "application/json"]))
        let preview = resolution.display
        #expect(captured.target == "/users/42?v=2")
        #expect(captured.values("X-Trace") == [preview.headers[0].value])
        #expect(captured.values("Accept") == [preview.headers[1].value])
        guard case .text(let body, _) = preview.body else { Issue.record("Expected a text body"); return }
        #expect(String(decoding: captured.body, as: UTF8.self) == body)
        // One value per dynamic token per snapshot.
        #expect(body.contains(preview.headers[0].value))
    }

    /// What Tavo reports about a sent request (URL, headers URLSession reports, errors) hides secrets in
    /// whatever encoding they were sent in; plain values stay readable.
    @Test func reportsAboutTheSentRequestRedactSecretsInEveryForm() async throws {
        let (resolution, captured) = try await send(HTTPRequest(
            url: "BASE/items/{{token}}", query: [KeyValue(name: "key", value: "{{token}}")],
            headers: [KeyValue(name: "X-Plain", value: "{{plain}}"), KeyValue(name: "X-Key", value: "{{token}}")]
        ), context(["plain": "visible"], secrets: ["token"]))
        let sentText = "\(captured.target) \(captured.headers.map { "\($0.name): \($0.value)" }.joined(separator: "; "))"
        #expect(sentText.contains("s3cr3t"))
        let redacted = resolution.redact(sentText)
        #expect(!redacted.contains("s3cr3t"))
        #expect(redacted.contains("visible"))
        #expect(redacted.contains(VariableContext.mask))
    }
}
