import Foundation
import Network
import Synchronization

/// A request exactly as it arrived on the socket: request line, header lines in order (duplicates
/// kept) and body bytes.
public struct CapturedRequest: Sendable, Hashable {
    public struct Line: Sendable, Hashable {
        public let name: String
        public let value: String
    }

    public let method: String
    /// The request-target as sent: origin form (`/path?query`) or, through a proxy, absolute form.
    public let target: String
    public let headers: [Line]
    public let body: Data

    public func values(_ name: String) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }
}

public struct Reply: Sendable {
    public var status: Int
    public var headers: [(String, String)]
    public var body: Data
    /// Accept the request but never answer, to exercise timeouts and cancellation.
    public var withhold = false
    /// Keep the connection open after replying instead of sending `Connection: close`.
    public var keepAlive = false

    public init(status: Int = 200, headers: [(String, String)] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func text(_ text: String, status: Int = 200, headers: [(String, String)] = []) -> Reply {
        Reply(status: status, headers: [("Content-Type", "text/plain; charset=utf-8")] + headers, body: Data(text.utf8))
    }

    public static func redirect(to location: String, status: Int = 302, headers: [(String, String)] = []) -> Reply {
        Reply(status: status, headers: [("Location", location)] + headers)
    }

    public static var withheld: Reply {
        var reply = Reply()
        reply.withhold = true
        return reply
    }
}

/// A minimal HTTP/1.1 server on 127.0.0.1 that records what clients actually send.
/// Bodies must use Content-Length (URLSession does for in-memory bodies); chunked uploads are not parsed.
public final class CaptureServer: Sendable {
    public let port: UInt16
    private let listener: NWListener
    private let queue: DispatchQueue
    private let captured = Mutex<[CapturedRequest]>([])
    private let connections = Mutex<[NWConnection]>([])
    private let handler: @Sendable (CapturedRequest) -> Reply

    public var requests: [CapturedRequest] { captured.withLock { $0 } }
    public var baseURL: String { "\(isTLS ? "https" : "http")://127.0.0.1:\(port)" }
    private let isTLS: Bool

    /// - Parameter identity: serve TLS with this identity instead of plain HTTP.
    public init(identity: SecIdentity? = nil, handler: @escaping @Sendable (CapturedRequest) -> Reply = { _ in .text("ok") }) async throws {
        let parameters: NWParameters
        if let identity {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec_identity_create(identity)!)
            parameters = NWParameters(tls: tls)
        } else {
            parameters = .tcp
        }
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "CaptureServer")

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                let result: Result<UInt16, any Error>? = switch state {
                case .ready: .success(listener.port?.rawValue ?? 0)
                case .failed(let error): .failure(error)
                default: nil
                }
                guard let result, resumed.withLock({ old in defer { old = true }; return !old }) else { return }
                continuation.resume(with: result)
            }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: queue)
        }

        self.port = port
        self.listener = listener
        self.queue = queue
        self.handler = handler
        self.isTLS = identity != nil
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    }

    deinit { stop() }

    public func stop() {
        listener.cancel()
        connections.withLock { $0.forEach { $0.cancel() } }
    }

    private func accept(_ connection: NWConnection) {
        connections.withLock { $0.append(connection) }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                self.respond(to: request, on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func respond(to request: CapturedRequest, on connection: NWConnection) {
        captured.withLock { $0.append(request) }
        let reply = handler(request)
        guard !reply.withhold else { return }
        var head = "HTTP/1.1 \(reply.status) \(HTTPURLResponse.localizedString(forStatusCode: reply.status).capitalized)\r\n"
        for (name, value) in reply.headers { head += "\(name): \(value)\r\n" }
        head += "Content-Length: \(reply.body.count)\r\n\(reply.keepAlive ? "" : "Connection: close\r\n")\r\n"
        connection.send(content: Data(head.utf8) + reply.body, completion: .contentProcessed { [weak self] _ in
            if reply.keepAlive { self?.receive(on: connection, buffer: Data()) } else { connection.cancel() }
        })
    }

    static func parse(_ buffer: Data) -> CapturedRequest? {
        guard let end = buffer.firstRange(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3 else { return nil }
        let headers = lines.dropFirst().compactMap { line -> CapturedRequest.Line? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return CapturedRequest.Line(
                name: String(line[..<colon]),
                value: line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            )
        }
        let length = headers.first { $0.name.lowercased() == "content-length" }.flatMap { Int($0.value) } ?? 0
        let bodyStart = end.upperBound
        guard buffer.count - bodyStart >= length else { return nil }
        return CapturedRequest(
            method: String(requestLine[0]),
            target: String(requestLine[1]),
            headers: headers,
            body: Data(buffer[bodyStart..<bodyStart + length])
        )
    }
}

/// A port on 127.0.0.1 that nothing listens on (bound briefly by the OS, then released).
public func unusedLoopbackPort() async throws -> UInt16 {
    let server = try await CaptureServer()
    let port = server.port
    server.stop()
    return port
}
