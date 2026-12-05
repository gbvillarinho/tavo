import Foundation

/// One variable definition in a collection, environment or the global scope.
/// A secret binding has no value in the file: the value lives in the Keychain under the binding id.
public struct VariableBinding: Codable, Hashable, Sendable, Identifiable {
    public enum Value: Hashable, Sendable {
        case literal(String)
        case secret
    }

    public var id: UUID
    public var name: String
    public var value: Value
    public var enabled: Bool
    public var description: String

    public init(id: UUID = UUID(), name: String, value: Value, enabled: Bool = true, description: String = "") {
        self.id = id
        self.name = name
        self.value = value
        self.enabled = enabled
        self.description = description
    }

    public var isSecret: Bool { value == .secret }

    /// The literal value, or `nil` for a secret.
    public var literal: String? {
        if case .literal(let text) = value { return text }
        return nil
    }

    /// Whether `name` can be referenced as `{{name}}`.
    public var hasValidName: Bool { Template.isValidName(name) }

    // Every key is always written, so a file that sets one explicitly round-trips; a secret binding
    // carries no `value` key, and a file that gives it one is reported as unsupported (read-only).
    private enum CodingKeys: String, CodingKey { case id, name, value, secret, enabled, description }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        if try c.decodeIfPresent(Bool.self, forKey: .secret) == true {
            value = .secret
        } else {
            value = .literal(try c.decodeIfPresent(String.self, forKey: .value) ?? "")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(description, forKey: .description)
        try c.encode(isSecret, forKey: .secret)
        if case .literal(let text) = value { try c.encode(text, forKey: .value) }
    }
}

/// `environments/<name>.env.json`: a named set of variables in a collection.
public struct EnvironmentDocument: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var order: Int
    /// Ask before sending a request with this environment selected (for example, production).
    public var confirmBeforeSending: Bool
    public var variables: [VariableBinding]

    public init(id: UUID = UUID(), name: String, order: Int = 0, confirmBeforeSending: Bool = false, variables: [VariableBinding] = []) {
        self.id = id
        self.name = name
        self.order = order
        self.confirmBeforeSending = confirmBeforeSending
        self.variables = variables
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, id, name, order, confirmBeforeSending, variables }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 0
        confirmBeforeSending = try c.decodeIfPresent(Bool.self, forKey: .confirmBeforeSending) ?? false
        variables = try c.decodeIfPresent([VariableBinding].self, forKey: .variables) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(supportedSchemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(order, forKey: .order)
        try c.encode(confirmBeforeSending, forKey: .confirmBeforeSending)
        try c.encode(variables, forKey: .variables)
    }
}

extension [VariableBinding] {
    /// Names of literal bindings that look like credentials and whose value is new or changed compared
    /// with `previous` (bindings matched by id). Values already in the file are not reported again.
    public func sensitiveNames(comparedTo previous: [VariableBinding]) -> [String] {
        let old = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        return compactMap { binding in
            guard let value = binding.literal, HTTPRequest.holdsLiteralCredential(value), HTTPRequest.isSensitiveName(binding.name),
                  old[binding.id]?.literal != value || old[binding.id]?.name != binding.name
            else { return nil }
            return seen.insert(binding.name).inserted ? binding.name : nil
        }
    }
}
