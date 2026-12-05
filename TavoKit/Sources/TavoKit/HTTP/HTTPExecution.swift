import Foundation

public struct HeaderField: Hashable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// The record of one Send: the immutable request snapshot and what happened to it.
public struct HTTPExecution: Sendable, Identifiable {
    public enum Outcome: Sendable {
        case response(HTTPResponse)
        case failure(HTTPFailure)
    }

    public let id: UUID
    /// The request exactly as it was when Send was pressed; later edits never affect it.
    public let request: HTTPRequest
    public let startedAt: Date
    public let duration: Duration
    public let outcome: Outcome
    /// Differences between the configured request and what URLSession was asked to send.
    public let warnings: [String]
    /// The URL and headers handed to URLSession. It may add or change transport-managed fields.
    public let url: URL?
    public let configuredHeaders: [HeaderField]
    public let redirects: [Redirect]
    /// `nil` when URLSession reported no metrics (for example, a request rejected before sending).
    public let metrics: TransferMetrics?

    public var response: HTTPResponse? {
        if case .response(let response) = outcome { return response }
        return nil
    }

    public var failure: HTTPFailure? {
        if case .failure(let failure) = outcome { return failure }
        return nil
    }
}

public struct HTTPResponse: Sendable {
    public let statusCode: Int
    /// As reported by URLSession: repeated fields are already combined and the original order is lost.
    public let headers: [HeaderField]
    /// Decoded body bytes (URLSession removes content encodings such as gzip).
    public let body: Data
    /// `false` when URLSession did not deliver the body at all (an empty `body` then means "unknown").
    public let bodyAvailable: Bool
    /// Set when reading stopped at the size limit; `body` is then only the beginning of the response.
    public let truncation: Truncation?
    public let url: URL?

    /// The registered reason phrase for the status code, or "" for an unregistered code. URLSession does
    /// not expose the phrase the server sent, and its own `localizedString(forStatusCode:)` says "no error" for 200.
    public var standardReason: String {
        Self.reasonPhrases[statusCode] ?? ""
    }

    // IANA HTTP Status Code Registry (RFC 9110 and the RFCs it references).
    private static let reasonPhrases: [Int: String] = [
        100: "Continue", 101: "Switching Protocols", 102: "Processing", 103: "Early Hints",
        200: "OK", 201: "Created", 202: "Accepted", 203: "Non-Authoritative Information", 204: "No Content",
        205: "Reset Content", 206: "Partial Content", 207: "Multi-Status", 208: "Already Reported", 226: "IM Used",
        300: "Multiple Choices", 301: "Moved Permanently", 302: "Found", 303: "See Other", 304: "Not Modified",
        305: "Use Proxy", 307: "Temporary Redirect", 308: "Permanent Redirect",
        400: "Bad Request", 401: "Unauthorized", 402: "Payment Required", 403: "Forbidden", 404: "Not Found",
        405: "Method Not Allowed", 406: "Not Acceptable", 407: "Proxy Authentication Required", 408: "Request Timeout",
        409: "Conflict", 410: "Gone", 411: "Length Required", 412: "Precondition Failed", 413: "Content Too Large",
        414: "URI Too Long", 415: "Unsupported Media Type", 416: "Range Not Satisfiable", 417: "Expectation Failed",
        421: "Misdirected Request", 422: "Unprocessable Content", 423: "Locked", 424: "Failed Dependency",
        425: "Too Early", 426: "Upgrade Required", 428: "Precondition Required", 429: "Too Many Requests",
        431: "Request Header Fields Too Large", 451: "Unavailable For Legal Reasons",
        500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable",
        504: "Gateway Timeout", 505: "HTTP Version Not Supported", 506: "Variant Also Negotiates",
        507: "Insufficient Storage", 508: "Loop Detected", 511: "Network Authentication Required",
    ]

    init(_ response: HTTPURLResponse, body: Data, bodyAvailable: Bool, truncation: Truncation?) {
        statusCode = response.statusCode
        headers = response.allHeaderFields
            .map { HeaderField(name: "\($0.key)", value: "\($0.value)") }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        self.body = body
        self.bodyAvailable = bodyAvailable
        self.truncation = truncation
        url = response.url
    }

    public func headerValue(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

public struct Truncation: Sendable, Hashable {
    /// Bytes kept.
    public let limit: Int
    /// The length the server announced, when it announced one.
    public let expectedLength: Int64?
}

public struct Redirect: Sendable, Hashable {
    public let statusCode: Int
    public let from: URL?
    public let to: URL?
    /// The method used for the next hop (URLSession turns POST into GET for 301/302/303).
    public let method: String?
    /// Credential headers removed because the next hop is a different origin.
    public let removedHeaders: [String]
}

public struct HTTPFailure: Error, Sendable, Hashable {
    public enum Category: String, Sendable, Hashable {
        case dns, connection, tls, timeout, canceled, invalidConfiguration, `protocol`, other
    }

    public let category: Category
    public let message: String
    /// The `URLError` code, when the failure came from URLSession.
    public let code: Int?

    public var title: String {
        switch category {
        case .dns: "Host not found"
        case .connection: "Connection failed"
        case .tls: "Secure connection failed"
        case .timeout: "Timed out"
        case .canceled: "Canceled"
        case .invalidConfiguration: "Request can't be sent"
        case .protocol: "Invalid response"
        case .other: "Request failed"
        }
    }

    init(category: Category, message: String, code: Int? = nil) {
        self.category = category
        self.message = message
        self.code = code
    }

    /// Classifies a URLSession error and explains what the user can do about it.
    public init(_ error: URLError, url: URL?, timeouts: (idle: TimeInterval, total: TimeInterval)) {
        let host = url.flatMap { url in url.host().map { host in url.port.map { "\(host):\($0)" } ?? host } } ?? "the server"
        let category: Category
        let advice: String
        switch error.code {
        case .cannotFindHost, .dnsLookupFailed:
            category = .dns
            advice = "Check the host name “\(url?.host() ?? "")” and your network or VPN."
        case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .resourceUnavailable,
             .internationalRoamingOff, .callIsActive, .dataNotAllowed:
            category = .connection
            advice = "Check that a server is running and reachable at \(host)."
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired:
            category = .tls
            advice = "The TLS connection to \(host) could not be established or its certificate is not trusted. Certificate verification stays on."
        case .timedOut:
            category = .timeout
            advice = "No data arrived for \(Int(timeouts.idle)) s, or the request took longer than \(Int(timeouts.total)) s."
        case .cancelled:
            category = .canceled
            advice = "The request was canceled."
        case .badURL, .unsupportedURL, .dataLengthExceedsMaximum, .appTransportSecurityRequiresSecureConnection:
            category = .invalidConfiguration
            advice = "URLSession refused to send this request."
        case .badServerResponse, .cannotParseResponse, .cannotDecodeRawData, .cannotDecodeContentData,
             .httpTooManyRedirects, .redirectToNonExistentLocation, .zeroByteResource:
            category = .protocol
            advice = "The server's response was not valid HTTP."
        default:
            category = .other
            advice = ""
        }
        let detail = "\(error.localizedDescription) (URLError \(error.code.rawValue))"
        self.init(category: category, message: advice.isEmpty ? detail : "\(advice) \(detail)", code: error.code.rawValue)
    }
}

/// Measurements URLSession reports for the final transaction. A `nil` value means unavailable, not zero.
public struct TransferMetrics: Sendable, Hashable {
    /// Request headers as URLSession reports it sent them, including fields it added itself
    /// (Host, Accept, Accept-Language, Accept-Encoding, Connection). Order and name case are not preserved.
    public var sentHeaders: [HeaderField]
    public var protocolName: String?
    public var remoteAddress: String?
    public var tlsVersion: String?
    public var reusedConnection: Bool
    public var dnsLookup: Duration?
    public var connect: Duration?
    public var tlsHandshake: Duration?
    /// From sending the request to the first response byte.
    public var timeToFirstByte: Duration?
    public var download: Duration?
    public var requestHeaderBytes: Int64
    public var requestBodyBytes: Int64
    public var responseHeaderBytes: Int64
    /// Body bytes as transferred, before content decoding.
    public var responseBodyBytes: Int64
    public var responseBodyBytesDecoded: Int64
}

extension TransferMetrics {
    init?(_ metrics: URLSessionTaskMetrics) {
        guard let t = metrics.transactionMetrics.last else { return nil }
        func span(_ start: Date?, _ end: Date?) -> Duration? {
            guard let start, let end else { return nil }
            return .seconds(end.timeIntervalSince(start))
        }
        sentHeaders = (t.request.allHTTPHeaderFields ?? [:])
            .map { HeaderField(name: $0.key, value: $0.value) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        protocolName = t.networkProtocolName
        remoteAddress = t.remoteAddress.map { address in t.remotePort.map { "\(address):\($0)" } ?? address }
        tlsVersion = t.negotiatedTLSProtocolVersion.map { version in
            switch version {
            case .TLSv13: "TLS 1.3"
            case .TLSv12: "TLS 1.2"
            case .TLSv11: "TLS 1.1"
            case .TLSv10: "TLS 1.0"
            default: "TLS (0x\(String(version.rawValue, radix: 16)))"
            }
        }
        reusedConnection = t.isReusedConnection
        dnsLookup = span(t.domainLookupStartDate, t.domainLookupEndDate)
        connect = span(t.connectStartDate, t.connectEndDate)
        tlsHandshake = span(t.secureConnectionStartDate, t.secureConnectionEndDate)
        timeToFirstByte = span(t.requestStartDate, t.responseStartDate)
        download = span(t.responseStartDate, t.responseEndDate)
        requestHeaderBytes = t.countOfRequestHeaderBytesSent
        requestBodyBytes = t.countOfRequestBodyBytesSent
        responseHeaderBytes = t.countOfResponseHeaderBytesReceived
        responseBodyBytes = t.countOfResponseBodyBytesReceived
        responseBodyBytesDecoded = t.countOfResponseBodyBytesAfterDecoding
    }
}
