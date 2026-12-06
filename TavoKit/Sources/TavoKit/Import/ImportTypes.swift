import Foundation

/// A source format Tavo imports (IO-01). Detection reads content, never the file extension alone.
public enum ImportFormat: String, Sendable, Codable, CaseIterable {
    case tavo, tavoEnvironment, postman, postmanEnvironment, bruno, insomnia, openAPI, har, curl, variables

    public var title: String {
        switch self {
        case .tavo: "Tavo collection"
        case .tavoEnvironment: "Tavo environment"
        case .postman: "Postman collection"
        case .postmanEnvironment: "Postman environment"
        case .bruno: "Bruno collection"
        case .insomnia: "Insomnia export"
        case .openAPI: "OpenAPI"
        case .har: "HAR"
        case .curl: "cURL command"
        case .variables: "Variables"
        }
    }

    /// Whether the import holds environments only, so it can only go into an existing collection.
    public var isEnvironmentOnly: Bool { [.tavoEnvironment, .postmanEnvironment, .variables].contains(self) }
}

/// Where imported content comes from. Nothing is ever written to it.
public enum ImportSource: Sendable, Equatable {
    /// A file or a collection directory chosen by the user.
    case url(URL)
    /// Pasted or piped text. `name` labels the result (for example the clipboard).
    case text(String, name: String)
}

/// What to do with values recognized as credentials. Recognition is a heuristic (names and known token
/// shapes); it can't prove that a value is not a credential.
public enum ImportCredentials: String, Sendable, Codable, CaseIterable {
    /// Recognized credentials become secret variables: their values go to the Keychain, never to files.
    /// Credentials that can't become a reference (inside bodies or URLs) are left out.
    case secrets
    /// Everything is written to the collection files as imported.
    case plainText
}

public struct ImportOptions: Sendable, Equatable {
    public var credentials: ImportCredentials
    /// Variable names already used where the import goes, so new secret variables don't take them.
    public var takenVariableNames: Set<String>

    public init(credentials: ImportCredentials = .secrets, takenVariableNames: Set<String> = []) {
        self.credentials = credentials
        self.takenVariableNames = takenVariableNames
    }
}

/// Findings use the export vocabulary: fatal blocks the import, security is about credentials, lossy is
/// something Tavo can't keep or sends differently, info is worth knowing. Never holds a value.
public typealias ImportFinding = ExportFinding

public enum ImportError: Error, Equatable, LocalizedError {
    case unreadable(String)
    case malformed(String)
    case unsupported(String)
    case tooLarge(String)
    case blocked([ImportFinding])
    case destination(String)
    case writeFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .unreadable(let reason): reason
        case .malformed(let reason): "The file is not valid: \(reason)"
        case .unsupported(let reason): reason
        case .tooLarge(let reason): reason
        case .blocked(let findings): "Import was stopped: " + findings.map { "\($0.entity.label): \($0.message)" }.joined(separator: " ")
        case .destination(let reason): reason
        case .writeFailed(let reason): "The import could not be written: \(reason) Nothing was changed."
        case .cancelled: "Import was cancelled. Nothing was changed."
        }
    }
}

/// The result of an import, in Tavo's model, before it is written.
public indirect enum ImportedNode: Sendable, Equatable {
    case folder(FolderManifest, [ImportedNode])
    case request(RequestDocument)
}

public struct ImportedCollection: Sendable, Equatable {
    public var manifest: CollectionManifest
    public var nodes: [ImportedNode]
    public var environments: [EnvironmentDocument]

    public var requests: [RequestDocument] {
        func walk(_ nodes: [ImportedNode]) -> [RequestDocument] {
            nodes.flatMap { node -> [RequestDocument] in
                switch node {
                case .folder(_, let children): walk(children)
                case .request(let document): [document]
                }
            }
        }
        return walk(nodes)
    }

    public var folderCount: Int {
        func walk(_ nodes: [ImportedNode]) -> Int {
            nodes.reduce(0) { count, node in
                if case .folder(_, let children) = node { return count + 1 + walk(children) }
                return count
            }
        }
        return walk(nodes)
    }
}

public struct ImportSummary: Sendable, Equatable {
    public var folders: Int
    public var requests: Int
    public var environments: Int
    public var variables: Int
    /// Secret variables created or kept (values, if any, go to the Keychain).
    public var secrets: Int
}

/// A previewed import: exactly what would be written, and every finding about it. Building one reads
/// the source and writes nothing.
public struct ImportPlan: Sendable {
    public let format: ImportFormat
    /// The detected format and version, for example “Postman Collection v2.1.0”.
    public let formatTitle: String
    public let options: ImportOptions
    public let content: ImportedCollection
    /// Most severe first.
    public let findings: [ImportFinding]
    /// Whether any value was recognized as a credential (the credentials choice then matters).
    public let hasCredentials: Bool
    /// Values for new secret variables, by binding id, to store in the Keychain after the import is
    /// written. Never written to files, logs or reports.
    public let secretValues: [UUID: String]
    /// Whether the source's own ids are kept (a Tavo collection imported as a new collection).
    public let keepsIDs: Bool

    public var suggestedName: String { content.manifest.name }
    public var blockers: [ImportFinding] { findings.filter { $0.severity == .fatal } }

    public var summary: ImportSummary {
        let bindings = content.manifest.variables + content.environments.flatMap(\.variables)
        return ImportSummary(folders: content.folderCount, requests: content.requests.count, environments: content.environments.count,
                             variables: bindings.count, secrets: bindings.count(where: \.isSecret))
    }
}

// MARK: Draft (format readers produce this; `ImportBuilder` finishes it)

/// Authentication as source formats describe it. Tavo's model has no credential modes yet, so the builder
/// turns the ones with a fixed wire form into headers or query parameters and reports the rest.
enum ImportedAuth: Equatable {
    case inherit
    case none
    case bearer(token: String, prefix: String)
    case basic(username: String, password: String)
    case apiKey(name: String, value: String, inQuery: Bool)
    case unsupported(String)
}

struct ImportDraft {
    var name: String
    var description = ""
    var variables: [VariableBinding] = []
    var auth: ImportedAuth = .none
    /// Collection-wide headers (Bruno, Insomnia v5): added to every request, which Tavo has no place for.
    var headers: [KeyValue] = []
    var items: [ImportNode] = []
    var environments: [EnvironmentDocument] = []
    /// Bindings the source marks secret while including a value.
    var declaredSecrets: Set<UUID> = []
    /// Collection, folder, request and environment ids come from the source (Tavo only).
    var keepsIDs = false
    var collectionID: UUID?
    var formatTitle: String

    init(name: String, formatTitle: String) {
        self.name = name
        self.formatTitle = formatTitle
    }
}

enum ImportNode {
    case folder(ImportFolder)
    case request(ImportRequest)
}

struct ImportFolder {
    var id = UUID()
    var name: String
    var description = ""
    var auth: ImportedAuth = .inherit
    var headers: [KeyValue] = []
    var items: [ImportNode] = []
}

struct ImportRequest {
    var id = UUID()
    var name: String
    var description = ""
    var auth: ImportedAuth = .inherit
    var http: HTTPRequest
}

extension Template {
    /// A valid, unused variable name derived from a header, parameter or other label.
    public static func variableName(for field: String, avoiding taken: Set<String>) -> String {
        var name = String(field.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) ? $0 : "_" })
        if !isValidName(name) { name = "_" + name }
        var candidate = name, suffix = 2
        while taken.contains(candidate) {
            candidate = "\(name)_\(suffix)"
            suffix += 1
        }
        return candidate
    }

    /// Literal text written so Tavo sends it unchanged: `{{` becomes `\{{`.
    static func literal(_ text: String) -> String {
        text.replacingOccurrences(of: "{{", with: "\\{{")
    }
}
