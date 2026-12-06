import Foundation

/// Postman Collection v2.1.0 (`*.postman_collection.json`) and Postman desktop environment files
/// (`*.postman_environment.json`, compared with files from Postman 12.39.6). No export timestamp or
/// producer claim is written. Folder and request ids are kept as item ids, the collection id as
/// `_postman_id`; variable binding ids have no place.
enum PostmanExport {
    static let schema = "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"
    static let dialect = TemplateDialect.doubleBrace("Postman")

    static func write(_ source: ExportSource, _ content: ExportContent, report: inout ExportReport) throws -> ExportArtifact {
        report.add("ids", .info, source.collectionEntity,
                   "Postman keeps the collection, folder, request and environment ids but not variable ids.")
        var environmentFiles: [(path: String, data: Data)] = []
        var taken = Set<String>()
        for environment in content.environments {
            try Task.checkCancellation()
            let name = ExportNaming.unique(environment.name, suffix: ".postman_environment.json", id: environment.id, taken: &taken)
            environmentFiles.append((name, self.environment(environment, report: &report).json))
        }
        if content.environments.count > 1 {
            report.add("environment-order", .lossy, source.collectionEntity, field: "environments",
                       "Postman imports each environment separately, so their order is not kept.")
        }

        guard source.scope.includesCollectionContent else {
            if environmentFiles.count == 1 { return ExportArtifact(layout: .file, suggestedName: environmentFiles[0].path, files: environmentFiles) }
            return ExportArtifact(layout: .directory, suggestedName: ExportNaming.fileName("\(content.manifest.name) Environments"), files: environmentFiles)
        }

        let base = ExportNaming.suggestedName(source, content)
        let collectionName = ExportNaming.unique(base, suffix: ".postman_collection.json", id: content.manifest.id, taken: &taken)
        let collection = try self.collection(source, content, report: &report).json
        if environmentFiles.isEmpty {
            return ExportArtifact(layout: .file, suggestedName: collectionName, files: [(collectionName, collection)])
        }
        return ExportArtifact(layout: .directory, suggestedName: base, files: [(collectionName, collection)] + environmentFiles)
    }

    private static func collection(_ source: ExportSource, _ content: ExportContent, report: inout ExportReport) throws -> ExportValue {
        let entity = source.collectionEntity
        var members: [(String, ExportValue)] = [
            ("info", .object([
                ("_postman_id", .string(content.manifest.id.uuidString.lowercased())),
                ("name", .string(content.manifest.name)),
            ] + described(content.manifest.description) + [
                ("schema", .string(schema)),
            ])),
            ("item", .array(try items(in: nil, source, content, report: &report))),
        ]
        if content.manifest.auth == .none { members.append(("auth", noAuth)) }
        let variables = ForeignSemantics.bindings(content.manifest.variables, entity: entity, scope: "collection",
                                                  keepsDisabled: true, keepsDescriptions: true, report: &report)
        if !variables.isEmpty {
            members.append(("variable", .array(variables.map { binding in
                var variable: [(String, ExportValue)] = [
                    ("key", .string(binding.name)),
                    ("value", .string(report.translate(binding.literal ?? "", dialect: dialect, entity: entity, field: "collection variable “\(binding.name)”"))),
                    ("type", .string("string")),
                ]
                if !binding.enabled { variable.append(("disabled", .bool(true))) }
                if !binding.description.isEmpty { variable.append(("description", .string(binding.description))) }
                return .object(variable)
            })))
        }
        return .object(members)
    }

    private static let noAuth = ExportValue.object([("type", .string("noauth"))])

    private static func described(_ description: String) -> [(String, ExportValue)] {
        description.isEmpty ? [] : [("description", .string(description))]
    }

    private static func items(in parent: UUID?, _ source: ExportSource, _ content: ExportContent, report: inout ExportReport) throws -> [ExportValue] {
        try source.children(of: parent).compactMap { node in
            try Task.checkCancellation()
            switch node {
            case .folder(let entry):
                guard let folder = content.folders[entry.id] else { return nil }
                var members: [(String, ExportValue)] = [
                    ("id", .string(entry.id.uuidString.lowercased())),
                    ("name", .string(folder.name)),
                ] + described(folder.description) + [
                    ("item", .array(try items(in: entry.id, source, content, report: &report))),
                ]
                if folder.auth == .none { members.append(("auth", noAuth)) }
                return .object(members)
            case .request(let entry):
                guard let document = content.requests[entry.id] else { return nil }
                return request(document, report: &report)
            }
        }
    }

    private static func request(_ document: RequestDocument, report: inout ExportReport) -> ExportValue {
        let http = document.http
        let entity = ExportEntity(kind: .request, id: document.id, name: document.name)
        func text(_ value: String, _ field: String, encode: Bool? = nil) -> String {
            let literal: ((String) -> String)? = encode.map { isName in { HTTPRequest.encodeQueryComponent($0, isName: isName) } }
            return report.translate(value, dialect: dialect, entity: entity, field: field, literal: literal)
        }

        var headers: [ExportValue] = http.headers.enumerated().map { index, row in
            var header: [(String, ExportValue)] = [
                ("key", .string(text(row.name, "header \(index + 1)"))),
                ("value", .string(text(row.value, "header \(index + 1) “\(row.name)”"))),
                ("type", .string("text")),
            ]
            if !row.enabled { header.append(("disabled", .bool(true))) }
            return .object(header)
        }

        var members: [(String, ExportValue)] = [("method", .string(http.method))]
        var body: ExportValue?
        if case .text(let raw, let contentType) = http.body {
            let language = BodyLanguage(contentType)
            body = .object([
                ("mode", .string("raw")),
                ("raw", .string(text(raw, "body"))),
                ("options", .object([("raw", .object([("language", .string(language.rawValue))]))])),
            ])
            if language.impliedContentType(differsFrom: contentType),
               !http.headers.contains(where: { $0.enabled && $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
                headers.append(.object([("key", .string("Content-Type")), ("value", .string(contentType)), ("type", .string("text"))]))
                report.add("content-type-header", .info, entity, field: "body",
                           "Postman sets the content type from the body's language, so “\(contentType)” is written as a Content-Type header.")
            }
        }
        members.append(("header", .array(headers)))
        if let body { members.append(("body", body)) }
        members.append(("url", url(http, text: text)))
        if document.auth == .none { members.append(("auth", noAuth)) }

        return .object([
            ("id", .string(document.id.uuidString.lowercased())),
            ("name", .string(document.name)),
            ("request", .object(members + described(document.description))),
            ("response", .array([])),
        ])
    }

    /// The URL object with `raw` and the structured parts built from the same strings, so they agree.
    private static func url(_ http: HTTPRequest, text: (String, String, Bool?) -> String) -> ExportValue {
        let written = text(http.url, "URL", nil)
        var query: [ExportValue] = []
        var sentItems: [String] = []

        // A query string typed into the URL is sent first by Tavo; Postman lists it as rows.
        let fragmentStart = written.firstIndex(of: "#") ?? written.endIndex
        let questionMark = written[..<fragmentStart].firstIndex(of: "?")
        if let questionMark {
            for pair in written[written.index(after: questionMark)..<fragmentStart].split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                var item: [(String, ExportValue)] = [("key", .string(String(parts[0])))]
                if parts.count > 1 { item.append(("value", .string(String(parts[1])))) } else { item.append(("value", .null)) }
                query.append(.object(item))
            }
        }
        for (index, row) in http.query.enumerated() where !(row.name.isEmpty && row.value.isEmpty) {
            let name = text(row.name, "query parameter \(index + 1)", true)
            let value = text(row.value, "query parameter \(index + 1) “\(row.name)”", false)
            var item: [(String, ExportValue)] = [("key", .string(name)), ("value", .string(value))]
            if row.enabled { sentItems.append(name + "=" + value) } else { item.append(("disabled", .bool(true))) }
            query.append(.object(item))
        }

        var members: [(String, ExportValue)] = [("raw", .string(ForeignSemantics.appendQuery(sentItems, to: written)))]
        var rest = String(written[..<(questionMark ?? fragmentStart)])
        if let scheme = rest.range(of: "://") {
            members.append(("protocol", .string(String(rest[..<scheme.lowerBound]))))
            rest = String(rest[scheme.upperBound...])
        }
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        var authority = String(rest[..<slash])
        var port: String?
        if let colon = authority.lastIndex(of: ":"), !authority[authority.index(after: colon)...].isEmpty,
           authority[authority.index(after: colon)...].allSatisfy(\.isNumber) {
            port = String(authority[authority.index(after: colon)...])
            authority = String(authority[..<colon])
        }
        if !authority.isEmpty { members.append(("host", .array(authority.split(separator: ".", omittingEmptySubsequences: false).map { .string(String($0)) }))) }
        if let port { members.append(("port", .string(port))) }
        if slash < rest.endIndex {
            let path = rest[rest.index(after: slash)...].split(separator: "/", omittingEmptySubsequences: false).map { ExportValue.string(String($0)) }
            members.append(("path", .array(path)))
        }
        if !query.isEmpty { members.append(("query", .array(query))) }
        if fragmentStart < written.endIndex { members.append(("hash", .string(String(written[written.index(after: fragmentStart)...])))) }
        return .object(members)
    }

    private static func environment(_ environment: EnvironmentDocument, report: inout ExportReport) -> ExportValue {
        let entity = ExportEntity(kind: .environment, id: environment.id, name: environment.name)
        ForeignSemantics.environment(environment, report: &report)
        let bindings = ForeignSemantics.bindings(environment.variables, entity: entity, scope: "environment",
                                                 keepsDisabled: true, keepsDescriptions: false, report: &report)
        return .object([
            ("id", .string(environment.id.uuidString.lowercased())),
            ("name", .string(environment.name)),
            ("values", .array(bindings.map { binding in
                .object([
                    ("key", .string(binding.name)),
                    ("value", .string(report.translate(binding.literal ?? "", dialect: dialect, entity: entity, field: "environment variable “\(binding.name)”"))),
                    ("type", .string(binding.isSecret ? "secret" : "default")),
                    ("enabled", .bool(binding.enabled)),
                ])
            })),
            ("_postman_variable_scope", .string("environment")),
        ])
    }
}

/// The raw-body language Postman and Bruno select from a content type, and the type each one sends.
enum BodyLanguage: String {
    case json, xml, html, javascript, text

    init(_ contentType: String) {
        let type = contentType.lowercased()
        if type.contains("json") { self = .json }
        else if type.contains("xml") { self = .xml }
        else if type.contains("html") { self = .html }
        else if type.contains("javascript") { self = .javascript }
        else { self = .text }
    }

    var contentType: String {
        switch self {
        case .json: "application/json"
        case .xml: "application/xml"
        case .html: "text/html"
        case .javascript: "application/javascript"
        case .text: "text/plain"
        }
    }

    func impliedContentType(differsFrom contentType: String) -> Bool {
        !contentType.isEmpty && contentType.caseInsensitiveCompare(self.contentType) != .orderedSame
    }
}

extension ExportNaming {
    /// A file name for `name` plus `suffix` that differs, ignoring case, from every name in `taken`; on a
    /// collision the id's first eight characters are appended.
    static func unique(_ name: String, suffix: String, id: UUID, taken: inout Set<String>) -> String {
        let base = fileName(name)
        let candidates = [base + suffix, "\(base)-\(id.uuidString.prefix(8).lowercased())" + suffix, "\(base)-\(id.uuidString.lowercased())" + suffix]
        let lowered = Set(taken.map { $0.lowercased() })
        let result = candidates.first { !lowered.contains($0.lowercased()) } ?? candidates[2]
        taken.insert(result)
        return result
    }
}
