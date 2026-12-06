import Foundation

/// Where a variable's value came from, for traces and the inspector.
public enum VariableSource: Hashable, Sendable, CustomStringConvertible {
    case temporary
    case environment(String)
    case collection
    case global

    public var description: String {
        switch self {
        case .temporary: "Temporary"
        case .environment(let name): "Environment “\(name)”"
        case .collection: "Collection"
        case .global: "Global"
        }
    }
}

/// A Keychain-backed binding: its owner scope and binding id. The caller maps it to a Keychain item.
public struct SecretRef: Hashable, Sendable {
    public enum Owner: Hashable, Sendable { case collection, global }
    public var owner: Owner
    public var binding: UUID

    public init(owner: Owner, binding: UUID) {
        self.owner = owner
        self.binding = binding
    }
}

/// What looking up a secret produced.
public enum SecretLookup: Hashable, Sendable {
    case value(String)
    /// Known to exist but not read (previews): shown masked, never sent.
    case hidden
    /// Not set on this Mac.
    case missing
    /// The Keychain could not be read (locked, access denied).
    case unavailable(String)
}

public struct VariableDefinition: Hashable, Sendable {
    public enum Value: Hashable, Sendable {
        case text(String)
        /// A value that is secret but given directly (for example `tavo send --secret-from-env`).
        case secretText(String)
        case secret(SecretRef)
    }

    public var name: String
    public var value: Value
    public var enabled: Bool
    public var source: VariableSource
    /// The value is this Mac's override of a shared binding.
    public var isLocalOverride: Bool
    public var bindingID: UUID?

    public init(name: String, value: Value, enabled: Bool = true, source: VariableSource, isLocalOverride: Bool = false, bindingID: UUID? = nil) {
        self.name = name
        self.value = value
        self.enabled = enabled
        self.source = source
        self.isLocalOverride = isLocalOverride
        self.bindingID = bindingID
    }

    public var isSecret: Bool {
        if case .text = value { return false }
        return true
    }
}

public enum VariableProblem: Hashable, Sendable, CustomStringConvertible {
    case undefined(String)
    case disabled(String)
    case secretMissing(String, VariableSource)
    case secretUnavailable(String, reason: String)
    case cycle([String])
    case tooDeep(String)
    case tooLarge(String)
    case unknownDynamic(String)
    case environmentMissing

    public var description: String {
        switch self {
        case .undefined(let name):
            "{{\(name)}} is not defined in the selected environment, the collection or the global variables."
        case .disabled(let name):
            "{{\(name)}} is defined but disabled."
        case .secretMissing(let name, let source):
            "{{\(name)}} is a secret (\(source.description.lowercased())) with no value on this Mac."
        case .secretUnavailable(let name, let reason):
            "{{\(name)}} could not be read from the Keychain: \(reason)"
        case .cycle(let names):
            "Variables refer to each other in a loop: \(names.map { "{{\($0)}}" }.joined(separator: " → "))."
        case .tooDeep(let name):
            "{{\(name)}} nests more than \(VariableContext.maxDepth) levels of variables."
        case .tooLarge(let name):
            "{{\(name)}} expands to more than 1 MiB."
        case .unknownDynamic(let name):
            "{{$\(name)}} is not a dynamic value. Use {{$uuid}}, {{$timestamp}} or {{$isoTimestamp}}."
        case .environmentMissing:
            "The selected environment no longer exists. Choose another environment."
        }
    }

    /// The variable a problem is about, if any.
    public var name: String? {
        switch self {
        case .undefined(let n), .disabled(let n), .secretMissing(let n, _), .secretUnavailable(let n, _),
             .tooDeep(let n), .tooLarge(let n): n
        case .unknownDynamic(let n): "$" + n
        case .cycle(let names): names.first
        case .environmentMissing: nil
        }
    }
}

/// Dynamic values, generated once per execution snapshot so every use of one token agrees.
public struct DynamicValues: Hashable, Sendable {
    public var uuid: String
    /// Unix time in whole seconds.
    public var timestamp: String
    public var isoTimestamp: String

    public init(now: Date = Date(), uuid: UUID = UUID()) {
        self.uuid = uuid.uuidString.lowercased()
        timestamp = String(Int(now.timeIntervalSince1970.rounded(.down)))
        isoTimestamp = now.formatted(.iso8601)
    }

    public static let names = ["uuid", "timestamp", "isoTimestamp"]

    func value(_ name: String) -> String? {
        switch name {
        case "uuid": uuid
        case "timestamp": timestamp
        case "isoTimestamp": isoTimestamp
        default: nil
        }
    }
}

/// The variables visible to one request, highest precedence first, frozen at the moment it is built.
/// One instance is built by `assemble` for previews, sends and the CLI alike.
public struct VariableContext: Sendable {
    public static let maxDepth = 32
    public static let maxExpandedBytes = 1 << 20
    public static let mask = "••••••••"

    /// Highest precedence first; within a scope, file order.
    public var definitions: [VariableDefinition]
    /// `nil` in previews: dynamic tokens are shown as written, since their values only exist at Send.
    public var dynamic: DynamicValues?
    /// Problems with the context itself, such as a selected environment that no longer exists.
    public var problems: [VariableProblem]
    /// The environment in effect, captured for the execution record.
    public var environment: (id: UUID, name: String)?

    public init(definitions: [VariableDefinition], dynamic: DynamicValues? = nil, problems: [VariableProblem] = [], environment: (id: UUID, name: String)? = nil) {
        self.definitions = definitions
        self.dynamic = dynamic
        self.problems = problems
        self.environment = environment
    }

    /// Precedence, highest first: temporary > selected environment > collection > global.
    /// A local override replaces the value of its own binding where that binding sits.
    public static func assemble(
        collection: CollectionSnapshot?,
        environmentID: UUID?,
        overrides: [UUID: String] = [:],
        globals: [VariableBinding],
        temporary: [VariableDefinition] = [],
        dynamic: DynamicValues? = nil
    ) -> VariableContext {
        func definitions(_ bindings: [VariableBinding], source: VariableSource, owner: SecretRef.Owner) -> [VariableDefinition] {
            bindings.map { binding in
                let value: VariableDefinition.Value
                var isOverride = false
                switch binding.value {
                case .secret:
                    value = .secret(SecretRef(owner: owner, binding: binding.id))
                case .literal(let text):
                    if owner == .collection, let local = overrides[binding.id] {
                        value = .text(local)
                        isOverride = true
                    } else {
                        value = .text(text)
                    }
                }
                return VariableDefinition(name: binding.name, value: value, enabled: binding.enabled, source: source, isLocalOverride: isOverride, bindingID: binding.id)
            }
        }

        var result = temporary
        var problems: [VariableProblem] = []
        var environment: (UUID, String)?
        if let environmentID {
            if let entry = collection?.environments.first(where: { $0.id == environmentID }) {
                environment = (entry.id, entry.document.name)
                result += definitions(entry.document.variables, source: .environment(entry.document.name), owner: .collection)
            } else {
                problems.append(.environmentMissing)
            }
        }
        if let collection {
            result += definitions(collection.manifest.variables, source: .collection, owner: .collection)
        }
        result += definitions(globals, source: .global, owner: .global)
        return VariableContext(definitions: result, dynamic: dynamic, problems: problems, environment: environment)
    }

    /// Every definition of `name`, highest precedence first; the first enabled one is in effect.
    public func definitions(named name: String) -> [VariableDefinition] {
        definitions.filter { $0.name == name }
    }

    public func resolve(_ text: String, secrets: (SecretRef) -> SecretLookup) -> TextResolution {
        withoutActuallyEscaping(secrets) { secrets in
            var resolver = Resolver(context: self, secrets: secrets)
            let expansion = resolver.expand(text)
            return TextResolution(text: expansion.real, display: expansion.display, containsSecret: expansion.secret, problems: problems + resolver.problems, references: resolver.references)
        }
    }
}

/// One resolved text. `display` masks secret-derived parts; `text` holds them (in memory only).
public struct TextResolution: Hashable, Sendable {
    public var text: String
    public var display: String
    public var containsSecret: Bool
    public var problems: [VariableProblem]
    /// Names referenced directly by the text, in order (dynamic values as `$name`).
    public var references: [String]
}

/// A piece of resolved text: literal text from the template, or the value of one reference.
struct Piece {
    var isLiteral: Bool
    var real: String
    var display: String
    var secret: Bool
}

/// One resolution pass. Values are cached per name, so each variable is expanded (and each secret
/// looked up) at most once per pass.
struct Resolver {
    struct Expansion {
        var real: String
        var display: String
        var secret: Bool
    }

    let context: VariableContext
    let secrets: (SecretRef) -> SecretLookup
    /// What `display` shows for a secret variable, by name.
    let secretDisplay: (String) -> String
    private(set) var problems: [VariableProblem] = []
    private(set) var references: [String] = []
    /// Secret values substituted in this pass, so displays of what was sent can redact them.
    private(set) var secretValues: Set<String> = []
    private var cache: [String: Expansion?] = [:]
    private var stack: [String] = []

    init(context: VariableContext, secrets: @escaping (SecretRef) -> SecretLookup,
         secretDisplay: @escaping (String) -> String = { _ in VariableContext.mask }) {
        self.context = context
        self.secrets = secrets
        self.secretDisplay = secretDisplay
    }

    mutating func expand(_ text: String) -> Expansion {
        let pieces = pieces(text)
        return Expansion(real: pieces.map(\.real).joined(), display: pieces.map(\.display).joined(), secret: pieces.contains { $0.secret })
    }

    /// Splits `text` into literal and substituted pieces. Unresolvable references keep their source
    /// text and record a problem, which blocks sending.
    mutating func pieces(_ text: String) -> [Piece] {
        let topLevel = stack.isEmpty
        return Template.parts(of: text).map { part in
            switch part {
            case .text(let literal):
                return Piece(isLiteral: true, real: literal, display: literal, secret: false)
            case .dynamic(let name):
                if topLevel { note("$" + name) }
                let token = "{{$\(name)}}"
                guard DynamicValues.names.contains(name) else {
                    record(.unknownDynamic(name))
                    return Piece(isLiteral: false, real: token, display: token, secret: false)
                }
                let value = context.dynamic?.value(name) ?? token
                return Piece(isLiteral: false, real: value, display: value, secret: false)
            case .variable(let name):
                if topLevel { note(name) }
                guard let value = value(of: name) else {
                    let token = "{{\(name)}}"
                    return Piece(isLiteral: false, real: token, display: token, secret: false)
                }
                return Piece(isLiteral: false, real: value.real, display: value.display, secret: value.secret)
            }
        }
    }

    private mutating func value(of name: String) -> Expansion? {
        if let cached = cache[name] { return cached }
        if let start = stack.firstIndex(of: name) {
            record(.cycle(Array(stack[start...]) + [name]))
            return nil
        }
        guard stack.count < VariableContext.maxDepth else {
            record(.tooDeep(name))
            return nil
        }
        let all = context.definitions(named: name)
        guard let definition = all.first(where: \.enabled) else {
            record(all.isEmpty ? .undefined(name) : .disabled(name))
            cache[name] = .some(nil)
            return nil
        }

        var result: Expansion?
        switch definition.value {
        case .text(let text):
            stack.append(name)
            let expanded = expand(text)
            stack.removeLast()
            if expanded.real.utf8.count > VariableContext.maxExpandedBytes {
                record(.tooLarge(name))
            } else {
                result = expanded
            }
        case .secretText(let text):
            // Secret values are opaque: never expanded, always masked.
            result = Expansion(real: text, display: secretDisplay(name), secret: true)
            if !text.isEmpty { secretValues.insert(text) }
        case .secret(let ref):
            switch secrets(ref) {
            case .value(let text):
                result = Expansion(real: text, display: secretDisplay(name), secret: true)
                if !text.isEmpty { secretValues.insert(text) }
            case .hidden: result = Expansion(real: VariableContext.mask, display: secretDisplay(name), secret: true)
            case .missing: record(.secretMissing(name, definition.source))
            case .unavailable(let reason): record(.secretUnavailable(name, reason: reason))
            }
        }
        cache[name] = .some(result)
        return result
    }

    private mutating func note(_ name: String) {
        if !references.contains(name) { references.append(name) }
    }

    private mutating func record(_ problem: VariableProblem) {
        if !problems.contains(problem) { problems.append(problem) }
    }
}
