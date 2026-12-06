import Foundation

/// The schema version this build reads and writes. Files with a higher version are never rewritten.
public let supportedSchemaVersion = 1

/// `collection.json` at the collection root.
public struct CollectionManifest: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var auth: Auth
    /// Collection-wide variables, the lowest shared scope (below the selected environment).
    public var variables: [VariableBinding]
    /// Free text about the collection, kept for people reading it (imported docs, notes).
    public var description: String

    public init(id: UUID = UUID(), name: String, auth: Auth = .none, variables: [VariableBinding] = [], description: String = "") {
        self.id = id
        self.name = name
        self.auth = auth
        self.variables = variables
        self.description = description
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, id, name, auth, variables, description }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        auth = try c.decodeIfPresent(Auth.self, forKey: .auth) ?? .none
        variables = try c.decodeIfPresent([VariableBinding].self, forKey: .variables) ?? []
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(supportedSchemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(auth, forKey: .auth)
        try c.encode(variables, forKey: .variables)
        // Optional so files without a description keep their bytes.
        if !description.isEmpty { try c.encode(description, forKey: .description) }
    }
}

/// `folder.json` inside a folder directory. The directory's position defines the parent.
public struct FolderManifest: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var order: Int
    public var auth: Auth
    public var description: String

    public init(id: UUID = UUID(), name: String, order: Int = 0, auth: Auth = .inherit, description: String = "") {
        self.id = id
        self.name = name
        self.order = order
        self.auth = auth
        self.description = description
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, id, name, order, auth, description }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 0
        auth = try c.decodeIfPresent(Auth.self, forKey: .auth) ?? .inherit
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(supportedSchemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(order, forKey: .order)
        try c.encode(auth, forKey: .auth)
        // Optional so files without a description keep their bytes.
        if !description.isEmpty { try c.encode(description, forKey: .description) }
    }
}

/// A `*.request.json` file. `name` is authoritative; the file name is only a readable label.
public struct RequestDocument: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    /// Position among siblings (folders and requests), ascending. Ties sort by name, then id.
    public var order: Int
    public var auth: Auth
    public var http: HTTPRequest
    public var description: String

    public init(id: UUID = UUID(), name: String, order: Int = 0, auth: Auth = .inherit, http: HTTPRequest, description: String = "") {
        self.id = id
        self.name = name
        self.order = order
        self.auth = auth
        self.http = http
        self.description = description
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, id, name, order, `protocol`, auth, http, description }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .protocol)
        guard kind == "http" else {
            throw DecodingError.dataCorruptedError(
                forKey: .protocol, in: c, debugDescription: "Protocol “\(kind)” is not supported by this version of Tavo."
            )
        }
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 0
        auth = try c.decodeIfPresent(Auth.self, forKey: .auth) ?? .inherit
        http = try c.decodeIfPresent(HTTPRequest.self, forKey: .http) ?? HTTPRequest()
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(supportedSchemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(order, forKey: .order)
        try c.encode("http", forKey: .protocol)
        try c.encode(auth, forKey: .auth)
        try c.encode(http, forKey: .http)
        // Optional so files without a description keep their bytes.
        if !description.isEmpty { try c.encode(description, forKey: .description) }
    }
}
