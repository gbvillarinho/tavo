import Foundation

/// Bruno OpenCollection 1.0.0, unbundled: `opencollection.yml`, a directory with `folder.yml` per folder,
/// one `.yml` per request and `environments/<name>.yml`. Written to match the reader in Bruno 4.4.0
/// (`@usebruno/filestore` 0.14.0), which:
/// - takes an item's name from `info.name` and orders siblings by `info.seq`;
/// - treats a missing `auth` as `none` and the string `inherit` as inherit;
/// - reads collection variables from `request.variables`;
/// - names an environment after its file, not its `name` key.
enum BrunoExport {
    static let dialect = TemplateDialect.doubleBrace("Bruno")
    static let version = "1.0.0"

    static func write(_ source: ExportSource, _ content: ExportContent, report: inout ExportReport) throws -> ExportArtifact {
        report.add("ids", .info, source.collectionEntity, "Bruno files have no ids; importing creates new identities.")
        let environments = try environmentFiles(content.environments, report: &report)
        if content.environments.count > 1 {
            let tavoOrder = content.environments.map(\.id)
            let byName = content.environments.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }.map(\.id)
            if tavoOrder != byName {
                report.add("environment-order", .lossy, source.collectionEntity, field: "environments",
                           "Bruno lists environments by name, so their Tavo order is not kept.")
            }
        }

        guard source.scope.includesCollectionContent else {
            if environments.count == 1 {
                return ExportArtifact(layout: .file, suggestedName: environments[0].fileName, files: [(environments[0].fileName, environments[0].data)])
            }
            report.add("environment-files", .info, source.collectionEntity,
                       "Bruno has no environment-only file: copy the environments folder into a Bruno collection.")
            return ExportArtifact(layout: .directory, suggestedName: ExportNaming.fileName("\(content.manifest.name) Bruno Environments"),
                                  files: environments.map { ("\(FileNaming.environmentsDirectory)/\($0.fileName)", $0.data) })
        }

        var files: [(path: String, data: Data)] = [("opencollection.yml", collection(source, content, report: &report).yaml)]
        func walk(_ parent: UUID?, directory: String) throws {
            var taken: Set<String> = parent == nil ? ["opencollection.yml", FileNaming.environmentsDirectory] : ["folder.yml"]
            let children = source.children(of: parent)
            if let firstRequest = children.firstIndex(where: { if case .request = $0 { true } else { false } }),
               children[firstRequest...].contains(where: { if case .folder = $0 { true } else { false } }) {
                let entity = parent.flatMap { id in content.folders[id].map { ExportEntity(kind: .folder, id: id, name: $0.name) } } ?? source.collectionEntity
                report.add("mixed-order", .lossy, entity, field: "order",
                           "Bruno orders folders and requests separately, so requests placed before folders here may move.")
            }
            var folderSeq = 0, requestSeq = 0
            for node in children {
                try Task.checkCancellation()
                switch node {
                case .folder(let entry):
                    guard let folder = content.folders[entry.id] else { continue }
                    folderSeq += 1
                    let name = FileNaming.uniqueName(for: folder.name, id: entry.id, suffix: "", fallback: "folder", existing: taken)
                    taken.insert(name)
                    let path = directory.isEmpty ? name : "\(directory)/\(name)"
                    var members: [(String, ExportValue)] = [
                        ("info", .object([("name", .string(folder.name)), ("type", .string("folder")), ("seq", .int(folderSeq))])),
                    ]
                    if folder.auth == .inherit { members.append(("request", .object([("auth", .string("inherit"))]))) }
                    if !folder.description.isEmpty { members.append(("docs", docs(folder.description))) }
                    files.append(("\(path)/folder.yml", ExportValue.object(members).yaml))
                    try walk(entry.id, directory: path)
                case .request(let entry):
                    guard let document = content.requests[entry.id] else { continue }
                    requestSeq += 1
                    let name = FileNaming.uniqueName(for: document.name, id: entry.id, suffix: ".yml", fallback: "request", existing: taken)
                    taken.insert(name)
                    files.append((directory.isEmpty ? name : "\(directory)/\(name)", request(document, seq: requestSeq, report: &report).yaml))
                }
            }
        }
        try walk(nil, directory: "")
        files += environments.map { ("\(FileNaming.environmentsDirectory)/\($0.fileName)", $0.data) }
        return ExportArtifact(layout: .directory, suggestedName: ExportNaming.suggestedName(source, content), files: files)
    }

    private static func collection(_ source: ExportSource, _ content: ExportContent, report: inout ExportReport) -> ExportValue {
        let entity = source.collectionEntity
        var members: [(String, ExportValue)] = [
            ("opencollection", .string(version)),
            ("info", .object([("name", .string(content.manifest.name))])),
        ]
        let variables = ForeignSemantics.bindings(content.manifest.variables, entity: entity, scope: "collection",
                                                  keepsDisabled: true, keepsDescriptions: true, report: &report)
        if !variables.isEmpty {
            members.append(("request", .object([("variables", .array(variables.map { binding in
                variable(binding, value: report.translate(binding.literal ?? "", dialect: dialect, entity: entity, field: "collection variable “\(binding.name)”"))
            }))])))
        }
        if !content.manifest.description.isEmpty { members.append(("docs", docs(content.manifest.description))) }
        return .object(members)
    }

    /// Collection and folder docs, as Bruno 4.4.0 writes them.
    private static func docs(_ text: String) -> ExportValue {
        .object([("content", .string(text)), ("type", .string("text/markdown"))])
    }

    private static func variable(_ binding: VariableBinding, value: String) -> ExportValue {
        var members: [(String, ExportValue)] = [("name", .string(binding.name)), ("value", .string(value))]
        if !binding.enabled { members.append(("disabled", .bool(true))) }
        if !binding.description.isEmpty { members.append(("description", .string(binding.description))) }
        return .object(members)
    }

    private static func request(_ document: RequestDocument, seq: Int, report: inout ExportReport) -> ExportValue {
        let http = document.http
        let entity = ExportEntity(kind: .request, id: document.id, name: document.name)
        func text(_ value: String, _ field: String, encode: Bool? = nil) -> String {
            let literal: ((String) -> String)? = encode.map { isName in { HTTPRequest.encodeQueryComponent($0, isName: isName) } }
            return report.translate(value, dialect: dialect, entity: entity, field: field, literal: literal)
        }

        // Bruno sends the URL and shows `params` beside it; the URL carries the enabled rows exactly as
        // Tavo would encode them, and the rows hold the same strings so the two agree.
        var params: [ExportValue] = []
        var sentItems: [String] = []
        for (index, row) in http.query.enumerated() where !(row.name.isEmpty && row.value.isEmpty) {
            let name = text(row.name, "query parameter \(index + 1)", encode: true)
            let value = text(row.value, "query parameter \(index + 1) “\(row.name)”", encode: false)
            var param: [(String, ExportValue)] = [("name", .string(name)), ("value", .string(value)), ("type", .string("query"))]
            if row.enabled { sentItems.append(name + "=" + value) } else { param.append(("disabled", .bool(true))) }
            params.append(.object(param))
        }
        var headers: [ExportValue] = http.headers.enumerated().map { index, row in
            var header: [(String, ExportValue)] = [
                ("name", .string(text(row.name, "header \(index + 1)"))),
                ("value", .string(text(row.value, "header \(index + 1) “\(row.name)”"))),
            ]
            if !row.enabled { header.append(("disabled", .bool(true))) }
            return .object(header)
        }

        var details: [(String, ExportValue)] = [
            ("method", .string(http.method)),
            ("url", .string(ForeignSemantics.appendQuery(sentItems, to: text(http.url, "URL")))),
        ]
        var body: ExportValue?
        if case .text(let raw, let contentType) = http.body {
            // Bruno reads json, text and xml raw bodies and sets the matching content type.
            let language = BodyLanguage(contentType)
            let mode: BodyLanguage = [.json, .xml].contains(language) ? language : .text
            body = .object([("type", .string(mode.rawValue)), ("data", .string(text(raw, "body")))])
            if mode.impliedContentType(differsFrom: contentType),
               !http.headers.contains(where: { $0.enabled && $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
                headers.append(.object([("name", .string("Content-Type")), ("value", .string(contentType))]))
                report.add("content-type-header", .info, entity, field: "body",
                           "Bruno sets the content type from the body mode, so “\(contentType)” is written as a Content-Type header.")
            }
        }
        if !headers.isEmpty { details.append(("headers", .array(headers))) }
        if !params.isEmpty { details.append(("params", .array(params))) }
        if let body { details.append(("body", body)) }
        if document.auth == .inherit { details.append(("auth", .string("inherit"))) }

        var request: [(String, ExportValue)] = [
            ("info", .object([("name", .string(document.name)), ("type", .string("http")), ("seq", .int(seq))])),
            ("http", .object(details)),
        ]
        if !document.description.isEmpty { request.append(("docs", .string(document.description))) }
        return .object(request)
    }

    private static func environmentFiles(_ environments: [EnvironmentDocument], report: inout ExportReport) throws -> [(fileName: String, data: Data)] {
        var taken = Set<String>()
        return try environments.map { environment in
            try Task.checkCancellation()
            let entity = ExportEntity(kind: .environment, id: environment.id, name: environment.name)
            ForeignSemantics.environment(environment, report: &report)
            // Bruno names the environment after the file, so the file must carry the exact name.
            var fileName = environment.name + ".yml"
            let representable = ExportNaming.fileName(environment.name, fallback: "") == environment.name
                && !taken.contains { $0.lowercased() == fileName.lowercased() }
            if !representable {
                fileName = ExportNaming.unique(environment.name, suffix: ".yml", id: environment.id, taken: &taken)
                report.add("environment-name", .lossy, entity, field: "name",
                           "Bruno names environments after their file, and this name can't be a file name as is; it becomes “\(fileName.dropLast(4))”.")
            } else {
                taken.insert(fileName)
            }
            let bindings = ForeignSemantics.bindings(environment.variables, entity: entity, scope: "environment",
                                                     keepsDisabled: true, keepsDescriptions: true, report: &report)
            let variables: [ExportValue] = bindings.map { binding in
                guard binding.isSecret else {
                    return variable(binding, value: report.translate(binding.literal ?? "", dialect: dialect, entity: entity,
                                                                     field: "environment variable “\(binding.name)”"))
                }
                var members: [(String, ExportValue)] = [("name", .string(binding.name)), ("secret", .bool(true))]
                if !binding.enabled { members.append(("disabled", .bool(true))) }
                if !binding.description.isEmpty { members.append(("description", .string(binding.description))) }
                return .object(members)
            }
            var members: [(String, ExportValue)] = [("name", .string(environment.name))]
            if !variables.isEmpty { members.append(("variables", .array(variables))) }
            return (fileName, ExportValue.object(members).yaml)
        }
    }
}
