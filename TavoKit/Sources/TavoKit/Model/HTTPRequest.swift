import Foundation

/// The version reported by the app, the CLI and the default `User-Agent`.
public let tavoVersion = "0.1.0"

/// An HTTP request definition as the user edits and saves it. Values are kept exactly as typed;
/// encoding happens only when the request is prepared for sending.
public struct HTTPRequest: Codable, Hashable, Sendable {
    public var method: String
    /// Scheme, host and path. The query lives in `query`, which is authoritative.
    public var url: String
    public var query: [KeyValue]
    public var headers: [KeyValue]
    public var body: HTTPBody

    public init(
        method: String = "GET",
        url: String = "",
        query: [KeyValue] = [],
        headers: [KeyValue] = [],
        body: HTTPBody = .none
    ) {
        self.method = method
        self.url = url
        self.query = query
        self.headers = headers
        self.body = body
    }

    private enum CodingKeys: String, CodingKey { case method, url, query, headers, body }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        method = try c.decodeIfPresent(String.self, forKey: .method) ?? "GET"
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        query = try c.decodeIfPresent([KeyValue].self, forKey: .query) ?? []
        headers = try c.decodeIfPresent([KeyValue].self, forKey: .headers) ?? []
        body = try c.decodeIfPresent(HTTPBody.self, forKey: .body) ?? .none
    }
}

/// One editable row (query parameter or header). Order and duplicates are significant.
public struct KeyValue: Codable, Hashable, Sendable, Identifiable {
    /// Row identity for editors only: not persisted and not part of equality.
    public var id = UUID()
    public var name: String
    public var value: String
    public var enabled: Bool

    public init(name: String, value: String, enabled: Bool = true) {
        self.name = name
        self.value = value
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey { case name, value, enabled }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(value, forKey: .value)
        try c.encode(enabled, forKey: .enabled)
    }

    public static func == (lhs: KeyValue, rhs: KeyValue) -> Bool {
        lhs.name == rhs.name && lhs.value == rhs.value && lhs.enabled == rhs.enabled
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        hasher.combine(value)
        hasher.combine(enabled)
    }
}

public enum HTTPBody: Hashable, Sendable {
    case none
    /// Text sent as UTF-8. `contentType` is applied unless a `Content-Type` header is set.
    case text(String, contentType: String)
}

extension HTTPBody: Codable {
    private enum CodingKeys: String, CodingKey { case type, text, contentType }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "none":
            self = .none
        case "text":
            self = .text(
                try c.decodeIfPresent(String.self, forKey: .text) ?? "",
                contentType: try c.decodeIfPresent(String.self, forKey: .contentType) ?? ""
            )
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "Body type “\(other)” is not supported by this version of Tavo."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try c.encode("none", forKey: .type)
        case .text(let text, let contentType):
            try c.encode("text", forKey: .type)
            try c.encode(text, forKey: .text)
            try c.encode(contentType, forKey: .contentType)
        }
    }
}

/// Authentication for a request, folder or collection. Credential-bearing modes arrive with Keychain support.
public enum Auth: Hashable, Sendable {
    case inherit
    case none
}

extension Auth: Codable {
    private enum CodingKeys: String, CodingKey { case type }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "inherit": self = .inherit
        case "none": self = .none
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "Authentication type “\(other)” is not supported by this version of Tavo."
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(self == .inherit ? "inherit" : "none", forKey: .type)
    }
}
