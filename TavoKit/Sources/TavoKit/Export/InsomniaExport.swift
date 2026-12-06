import Foundation

/// Insomnia JSON export format 4: one workspace resource graph with explicit parent ids. Current
/// Insomnia writes v5 YAML but still imports this format. Resource ids are derived from Tavo's shared
/// ids, so the same collection always produces the same file. Collection variables become the base
/// environment and each Tavo environment a sub-environment; nothing is promoted to Insomnia's globals.
enum InsomniaExport {
    static let dialect = TemplateDialect.insomnia

    static func write(_ source: ExportSource, _ content: ExportContent, report: inout ExportReport) throws -> ExportArtifact {
        report.add("ids", .info, source.collectionEntity,
                   "Insomnia resource ids are derived from Tavo's ids; variable ids have no place.")
        let workspaceID = "wrk_" + hex(content.manifest.id)
        let baseID = "env_" + hex(content.manifest.id)
        var resources: [ExportValue] = [
            .object([
                ("_id", .string(workspaceID)), ("_type", .string("workspace")), ("parentId", .null),
                ("name", .string(source.scope.includesCollectionContent ? content.manifest.name : "\(content.manifest.name) Environments")),
                ("description", .string(source.scope.includesCollectionContent ? content.manifest.description : "")), ("scope", .string("collection")),
            ]),
        ]
        if !source.scope.includesCollectionContent {
            report.add("imports-as-collection", .info, source.collectionEntity,
                       "Insomnia imports environments as part of a workspace, so this file imports as a collection holding them.")
        }

        let collectionVariables = source.scope.includesCollectionContent ? content.manifest.variables : []
        resources.append(environment(id: baseID, parent: workspaceID, name: "Base Environment", sortKey: 0, bindings: collectionVariables,
                                     entity: source.collectionEntity, scope: "collection", report: &report))
        for (index, document) in content.environments.enumerated() {
            try Task.checkCancellation()
            ForeignSemantics.environment(document, report: &report)
            resources.append(environment(id: "env_" + hex(document.id), parent: baseID, name: document.name, sortKey: (index + 1) * 1000,
                                         bindings: document.variables, entity: ExportEntity(kind: .environment, id: document.id, name: document.name),
                                         scope: "environment", report: &report))
        }

        if source.scope.includesCollectionContent {
            func walk(_ parent: UUID?, parentID: String) throws {
                for (index, node) in source.children(of: parent).enumerated() {
                    try Task.checkCancellation()
                    let sortKey = ExportValue.int((index + 1) * 1000)
                    switch node {
                    case .folder(let entry):
                        guard let folder = content.folders[entry.id] else { continue }
                        let id = "fld_" + hex(entry.id)
                        var members: [(String, ExportValue)] = [
                            ("_id", .string(id)), ("_type", .string("request_group")), ("parentId", .string(parentID)),
                            ("name", .string(folder.name)), ("description", .string(folder.description)),
                            ("environment", .object([])), ("environmentPropertyOrder", .null), ("metaSortKey", sortKey),
                        ]
                        if folder.auth == .none { members.append(("authentication", .object([("type", .string("none"))]))) }
                        resources.append(.object(members))
                        try walk(entry.id, parentID: id)
                    case .request(let entry):
                        guard let document = content.requests[entry.id] else { continue }
                        resources.append(request(document, parentID: parentID, sortKey: sortKey, report: &report))
                    }
                }
            }
            try walk(nil, parentID: workspaceID)
        }

        let export = ExportValue.object([
            ("_type", .string("export")),
            ("__export_format", .int(4)),
            ("__export_source", .string("tavo:\(tavoVersion)")),
            ("resources", .array(resources)),
        ])
        let name = ExportNaming.fileName(ExportNaming.suggestedName(source, content)) + ".insomnia.json"
        return ExportArtifact(layout: .file, suggestedName: name, files: [(name, export.json)])
    }

    private static func environment(
        id: String, parent: String, name: String, sortKey: Int, bindings: [VariableBinding], entity: ExportEntity, scope: String, report: inout ExportReport
    ) -> ExportValue {
        // An object map can hold neither disabled bindings nor two values for one name.
        let kept = ForeignSemantics.bindings(bindings, entity: entity, scope: scope, keepsDisabled: false, keepsDescriptions: false, report: &report)
        let data = kept.map { binding in
            (binding.name, ExportValue.string(report.translate(binding.literal ?? "", dialect: dialect, entity: entity, field: "\(scope) variable “\(binding.name)”")))
        }
        return .object([
            ("_id", .string(id)), ("_type", .string("environment")), ("parentId", .string(parent)), ("name", .string(name)),
            ("data", .object(data)), ("dataPropertyOrder", .object([("&", .array(kept.map { .string($0.name) }))])),
            ("color", .null), ("isPrivate", .bool(false)), ("metaSortKey", .int(sortKey)),
        ])
    }

    private static func request(_ document: RequestDocument, parentID: String, sortKey: ExportValue, report: inout ExportReport) -> ExportValue {
        let http = document.http
        let entity = ExportEntity(kind: .request, id: document.id, name: document.name)
        func text(_ value: String, _ field: String) -> String {
            report.translate(value, dialect: dialect, entity: entity, field: field)
        }
        func rows(_ rows: [KeyValue], kind: String) -> ExportValue {
            .array(rows.enumerated().compactMap { index, row in
                if kind == "query parameter" && row.name.isEmpty && row.value.isEmpty { return nil }
                return .object([
                    ("name", .string(text(row.name, "\(kind) \(index + 1)"))),
                    ("value", .string(text(row.value, "\(kind) \(index + 1) “\(row.name)”"))),
                    ("disabled", .bool(!row.enabled)),
                ])
            })
        }
        let body: ExportValue = if case .text(let raw, let contentType) = http.body {
            .object([("mimeType", .string(contentType)), ("text", .string(text(raw, "body")))])
        } else {
            .object([])
        }
        return .object([
            ("_id", .string("req_" + hex(document.id))), ("_type", .string("request")), ("parentId", .string(parentID)),
            ("name", .string(document.name)), ("description", .string(document.description)),
            ("url", .string(text(http.url, "URL"))), ("method", .string(http.method)),
            ("body", body), ("parameters", rows(http.query, kind: "query parameter")), ("headers", rows(http.headers, kind: "header")),
            ("authentication", document.auth == .none ? .object([("type", .string("none"))]) : .object([])),
            ("metaSortKey", sortKey), ("settingEncodeUrl", .bool(true)),
        ])
    }

    private static func hex(_ id: UUID) -> String {
        id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }
}
