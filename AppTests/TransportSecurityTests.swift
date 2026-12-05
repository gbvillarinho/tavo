import Foundation
import Testing
import TavoKit
import TavoTestSupport

/// App Transport Security as configured by App/Info.plist. ATS reads the main bundle's Info.plist, so
/// these tests mean something only when hosted in Tavo.app.
@MainActor
@Suite(.enabled(if: Bundle.main.bundleIdentifier == "dev.tavo.Tavo", "Needs the Tavo.app Info.plist (hosted app tests)"))
struct TransportSecurityTests {
    /// ATS always allows `localhost` and IP literals; a named host over plain http needs NSAllowsArbitraryLoads.
    @Test func plainHTTPToANamedHostIsAllowed() async throws {
        // Reached through a loopback proxy, so there is no DNS lookup and no traffic leaves the machine.
        let proxy = try await CaptureServer { .text("proxied \($0.target)") }
        defer { proxy.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable: 1,
            kCFNetworkProxiesHTTPProxy: "127.0.0.1",
            kCFNetworkProxiesHTTPPort: Int(proxy.port),
        ]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let (data, response) = try await session.data(from: URL(string: "http://api.tavo-ats.test/status")!)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self) == "proxied http://api.tavo-ats.test/status")
    }

    @Test func selfSignedHTTPSIsStillRejected() async throws {
        let server = try await CaptureServer(identity: TestResources.selfSignedIdentity())
        defer { server.stop() }
        let execution = await HTTPExecutor().execute(HTTPRequest(url: server.baseURL + "/"))
        #expect(execution.failure?.category == .tls)
        #expect(server.requests.isEmpty)
    }
}
