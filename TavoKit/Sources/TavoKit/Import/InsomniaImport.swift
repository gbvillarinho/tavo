import Foundation

/// Insomnia export format 4 (JSON resources linked by `parentId`) and the v5 YAML files
/// (`collection.insomnia.rest/5.0`, `environment.insomnia.rest/5.0`; shape checked against Insomnia's
/// `import-v5-parser.ts`). Templates are Nunjucks: plain references and uuid/now tags translate, other
/// tags are reported. The base environment becomes collection variables; sub-environments become
/// environments. Nested environment objects become dotted names (`{{ _.api.host }}` → `{{api.host}}`).
enum InsomniaImport {
    // MARK: v4

    static func v4(_ root: ImportValue, name: String, report: inout ExportReport) throws(ImportError) -> ImportDraft {
        guard root["__export_format"]?.int == 4 else {
            throw .unsupported("Insomnia export format \(root["__export_format"]?.text ?? "?") is not supported. Export from Insomnia in its current format (v4 JSON or v5 YAML).")
        }
        let resources = root["resources"]?.array ?? []
        let workspaces = resources.filter { $0["_type"]?.string == "workspace" }
        var draft = ImportDraft(name: workspaces.first?["name"]?.text ?? name, formatTitle: "Insomnia export format 4")
        if workspaces.count == 1 { draft.description = workspaces[0]["description"]?.text ?? "" }
        let collection = ExportEntity(kind: .collection, id: UUID(), name: draft.name)

        var children: [String: [ImportValue]] = [:]
        for resource in resources {
            children[resource["parentId"]?.text ?? "", default: []].append(resource)
        }
        func sorted(_ items: [ImportValue]) -> [ImportValue] {
            items.enumerated().sorted { a, b in
                let x = a.element["metaSortKey"]?.text.flatMap(Double.init) ?? 0, y = b.element["metaSortKey"]?.text.flatMap(Double.init) ?? 0
                return x != y ? x < y : a.offset < b.offset
            }.map(\.element)
        }
        var reported = Set<String>()
        func nodes(under parent: String, depth: Int) throws(ImportError) -> [ImportNode] {
            guard depth < 64 else { throw .unsupported("The export's folders are nested too deeply.") }
            var result: [ImportNode] = []
            for resource in sorted(children[parent] ?? []) {
                let id = resource["_id"]?.text ?? ""
                switch resource["_type"]?.string {
                case "request_group":
                    var folder = ImportFolder(name: resource["name"]?.text ?? "")
                    folder.description = resource["description"]?.text ?? ""
                    let entity = ExportEntity(kind: .folder, id: folder.id, name: folder.name)
                    folder.auth = auth(resource["authentication"], missing: .inherit, report: &report, entity: entity)
                    folder.headers = rows(resource["headers"], report: &report, entity: entity, kind: "header")
                    if let data = resource["environment"]?.members, !data.isEmpty { folderVariables(&report, entity) }
                    if hasScripts(resource) { report.scripts(entity) }
                    folder.items = try nodes(under: id, depth: depth + 1)
                    result.append(.folder(folder))
                case "request":
                    result.append(.request(request(resource, report: &report)))
                case "grpc_request", "websocket_request", "socketio_request", "mcp_request":
                    let entity = ExportEntity(kind: .request, id: UUID(), name: resource["name"]?.text ?? "")
                    report.add("protocol-unsupported", .lossy, entity, "This kind of request is not supported yet, so it was not imported.")
                default:
                    continue
                }
            }
            return result
        }
        for workspace in workspaces {
            let workspaceID = workspace["_id"]?.text ?? ""
            let items = try nodes(under: workspaceID, depth: 0)
            if workspaces.count == 1 {
                draft.items = items
            } else {
                var folder = ImportFolder(name: workspace["name"]?.text ?? "Workspace")
                folder.items = items
                draft.items.append(.folder(folder))
            }
            for resource in children[workspaceID] ?? [] {
                switch resource["_type"]?.string {
                case "environment":
                    // The base environment holds collection variables; its children are the environments.
                    draft.variables += bindings(resource["data"], order: resource["dataPropertyOrder"], report: &report, entity: collection, scope: "collection")
                    for sub in sorted(children[resource["_id"]?.text ?? ""] ?? []) where sub["_type"]?.string == "environment" {
                        var document = EnvironmentDocument(name: sub["name"]?.text ?? "")
                        let entity = ExportEntity(kind: .environment, id: document.id, name: document.name)
                        document.variables = bindings(sub["data"], order: sub["dataPropertyOrder"], report: &report, entity: entity, scope: "environment")
                        draft.environments.append(document)
                    }
                case "api_spec":
                    if reported.insert("api_spec").inserted, !(resource["contents"]?.text ?? "").isEmpty {
                        report.add("api-spec", .info, collection, "The design document is not imported; import it separately as OpenAPI if you need it.")
                    }
                case "unit_test_suite":
                    if reported.insert("tests").inserted { report.scripts(collection, kind: "Tests") }
                case "cookie_jar":
                    if !(resource["cookies"]?.array ?? []).isEmpty, reported.insert("cookies").inserted {
                        report.add("cookies", .info, collection, "Stored cookies are not imported.")
                    }
                default: break
                }
            }
        }
        if workspaces.count > 1 {
            report.add("workspaces", .info, collection, "The export has \(workspaces.count) workspaces; each became a folder.")
        }
        return draft
    }

    private static func folderVariables(_ report: inout ExportReport, _ entity: ExportEntity) {
        report.add("folder-variables", .lossy, entity, field: "variables",
                   "Tavo has no folder variables yet; they were not imported.", remedy: "Add them as collection or environment variables.")
    }

    private static func hasScripts(_ resource: ImportValue) -> Bool {
        let scripts = [resource["preRequestScript"], resource["afterResponseScript"], resource["scripts"]?["preRequest"], resource["scripts"]?["afterResponse"]]
        return scripts.contains { !($0?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func request(_ resource: ImportValue, report: inout ExportReport) -> ImportRequest {
        var request = ImportRequest(name: resource["name"]?.text ?? "", http: HTTPRequest())
        let entity = ExportEntity(kind: .request, id: request.id, name: request.name)
        func text(_ value: String, _ field: String) -> String { ImportText.nunjucks(value, report: &report, entity: entity, field: field) }
        request.description = resource["description"]?.text ?? resource["meta"]?["description"]?.text ?? ""
        request.http.method = resource["method"]?.text ?? "GET"
        // Insomnia sends the URL with its own query string, then the parameter rows.
        var url = text(resource["url"]?.text ?? "", "URL")
        let pathValues = (resource["pathParameters"]?.array ?? []).compactMap { row -> (String, String)? in
            guard let name = row["name"]?.text else { return nil }
            return (name, text(row["value"]?.text ?? "", "path parameter “\(name)”"))
        }
        url = ImportText.substitutePathVariables(url, values: pathValues, report: &report, entity: entity)
        let (base, urlQuery) = ImportText.splitQuery(url)
        request.http.url = base
        request.http.query = urlQuery + rows(resource["parameters"], report: &report, entity: entity, kind: "query parameter")
        request.http.headers = rows(resource["headers"], report: &report, entity: entity, kind: "header")
        request.auth = auth(resource["authentication"], missing: .inherit, report: &report, entity: entity)

        let body = resource["body"]
        let mimeType = body?["mimeType"]?.text ?? ""
        if let raw = body?["text"]?.text {
            if mimeType == "application/graphql" {
                let parsed = try? ImportValue.parse(raw)
                request.http.body = ImportText.graphQLBody(query: text(parsed?["query"]?.text ?? raw, "body"),
                                                          variables: text(parsed?["variables"]?.jsonText ?? "", "body"))
                report.add("graphql-as-json", .info, entity, field: "body", "The GraphQL query became the JSON body it is sent as.")
            } else {
                request.http.body = .text(text(raw, "body"), contentType: mimeType)
            }
        } else if mimeType == "application/x-www-form-urlencoded" {
            request.http.body = ImportText.formBody(rows(body?["params"], report: &report, entity: entity, kind: "form field"), report: &report, entity: entity)
        } else if mimeType == "multipart/form-data" {
            report.unsupportedBody("Multipart form", entity)
        } else if body?["fileName"] != nil {
            report.unsupportedBody("File", entity)
        }
        if hasScripts(resource) { report.scripts(entity) }
        return request
    }

    private static func rows(_ value: ImportValue?, report: inout ExportReport, entity: ExportEntity, kind: String) -> [KeyValue] {
        (value?.array ?? []).compactMap { row in
            guard let name = row["name"]?.text else { return nil }
            if row["type"]?.string == "file" { return nil }
            return KeyValue(name: ImportText.nunjucks(name, report: &report, entity: entity, field: kind),
                            value: ImportText.nunjucks(row["value"]?.text ?? "", report: &report, entity: entity, field: "\(kind) “\(name)”"),
                            enabled: !(row["disabled"]?.bool ?? false))
        }
    }

    private static func auth(_ value: ImportValue?, missing: ImportedAuth, report: inout ExportReport, entity: ExportEntity) -> ImportedAuth {
        guard let value, let type = value["type"]?.string else { return missing }
        if value["disabled"]?.bool == true { return .none }
        func text(_ key: String) -> String { ImportText.nunjucks(value[key]?.text ?? "", report: &report, entity: entity, field: "authentication") }
        switch type {
        case "none": return .none
        case "inherit": return .inherit
        case "bearer":
            let prefix = value["prefix"]?.text ?? ""
            return .bearer(token: text("token"), prefix: prefix.isEmpty ? "Bearer" : prefix)
        case "basic":
            if value["useISO88591"]?.bool == true {
                report.add("auth-encoding", .lossy, entity, field: "authentication", "Insomnia encodes these credentials as ISO 8859-1; Tavo encodes them as UTF-8.")
            }
            return .basic(username: text("username"), password: text("password"))
        case "apikey": return .apiKey(name: text("key"), value: text("value"), inQuery: value["addTo"]?.string == "queryParams")
        default:
            let names = ["oauth2": "OAuth 2.0", "oauth1": "OAuth 1.0", "digest": "Digest", "iam": "AWS IAM", "ntlm": "NTLM", "hawk": "Hawk",
                         "asap": "ASAP", "netrc": "Netrc", "singleToken": "Single token"]
            return .unsupported(names[type] ?? "“\(type)”")
        }
    }

    /// Environment data as bindings, in `dataPropertyOrder` when present. Nested objects become dotted names.
    private static func bindings(_ data: ImportValue?, order: ImportValue?, report: inout ExportReport, entity: ExportEntity, scope: String) -> [VariableBinding] {
        guard var members = data?.members else { return [] }
        if let keys = order?["&"]?.array?.compactMap(\.text) {
            members.sort { (keys.firstIndex(of: $0.0) ?? Int.max) < (keys.firstIndex(of: $1.0) ?? Int.max) }
        }
        var result: [VariableBinding] = []
        func add(_ name: String, _ value: ImportValue) {
            switch value {
            case .object(let nested):
                for (key, child) in nested { add("\(name).\(key)", child) }
            case .array:
                report.add("variable-array", .lossy, entity, field: "\(scope) variable “\(name)”", "Lists can't be variables in Tavo; the value became JSON text.")
                result.append(VariableBinding(name: name, value: .literal(value.jsonText)))
            case .null:
                result.append(VariableBinding(name: name, value: .literal("")))
            default:
                result.append(VariableBinding(name: name, value: .literal(ImportText.nunjucks(value.text ?? "", report: &report, entity: entity, field: "\(scope) variable “\(name)”"))))
            }
            if !Template.isValidName(name) {
                report.add("variable-name", .lossy, entity, field: "\(scope) variable “\(name)”",
                           "“\(name)” is not a valid Tavo variable name, so requests can't refer to it.")
            }
        }
        for (key, value) in members { add(key, value) }
        return result
    }

    // MARK: v5

    static func v5(_ root: ImportValue, name: String, report: inout ExportReport) throws(ImportError) -> ImportDraft {
        let type = root["type"]?.string ?? ""
        guard ["collection.insomnia.rest/5.0", "environment.insomnia.rest/5.0"].contains(type) else {
            throw .unsupported("The Insomnia file type “\(type)” is not supported. Tavo imports collections (collection.insomnia.rest/5.0) and environments (environment.insomnia.rest/5.0).")
        }
        var draft = ImportDraft(name: root["name"]?.text ?? name, formatTitle: "Insomnia v5 (\(type))")
        draft.description = root["meta"]?["description"]?.text ?? ""
        let collection = ExportEntity(kind: .collection, id: UUID(), name: draft.name)
        draft.headers = rows(root["headers"], report: &report, entity: collection, kind: "header")
        draft.auth = auth(root["authentication"], missing: .none, report: &report, entity: collection)
        if hasScripts(root) { report.scripts(collection) }
        if !(root["cookieJar"]?["cookies"]?.array ?? []).isEmpty { report.add("cookies", .info, collection, "Stored cookies are not imported.") }
        if root["testSuites"] != nil { report.scripts(collection, kind: "Tests") }
        if let spec = root["spec"]?["contents"], spec.members?.isEmpty == false {
            report.add("api-spec", .info, collection, "The design document is not imported; import it separately as OpenAPI if you need it.")
        }

        func sorted(_ items: [ImportValue]) -> [ImportValue] {
            items.enumerated().sorted { a, b in
                let x = a.element["meta"]?["sortKey"]?.text.flatMap(Double.init) ?? 0, y = b.element["meta"]?["sortKey"]?.text.flatMap(Double.init) ?? 0
                return x != y ? x < y : a.offset < b.offset
            }.map(\.element)
        }
        func nodes(_ items: [ImportValue], depth: Int) throws(ImportError) -> [ImportNode] {
            guard depth < 64 else { throw .unsupported("The collection's folders are nested too deeply.") }
            var result: [ImportNode] = []
            for item in sorted(items) {
                if item["url"] != nil || item["method"] != nil {
                    if item["reflectionApi"] != nil || (item["meta"]?["id"]?.text ?? "").hasPrefix("ws-req") || (item["meta"]?["id"]?.text ?? "").hasPrefix("socketio-req") {
                        report.add("protocol-unsupported", .lossy, ExportEntity(kind: .request, id: UUID(), name: item["name"]?.text ?? ""),
                                   "This kind of request is not supported yet, so it was not imported.")
                        continue
                    }
                    result.append(.request(request(item, report: &report)))
                } else {
                    var folder = ImportFolder(name: item["name"]?.text ?? "")
                    folder.description = item["meta"]?["description"]?.text ?? ""
                    let entity = ExportEntity(kind: .folder, id: folder.id, name: folder.name)
                    folder.auth = auth(item["authentication"], missing: .inherit, report: &report, entity: entity)
                    folder.headers = rows(item["headers"], report: &report, entity: entity, kind: "header")
                    if let data = item["environment"]?.members, !data.isEmpty { folderVariables(&report, entity) }
                    if hasScripts(item) { report.scripts(entity) }
                    folder.items = try nodes(item["children"]?.array ?? [], depth: depth + 1)
                    result.append(.folder(folder))
                }
            }
            return result
        }
        draft.items = try nodes(root["collection"]?.array ?? [], depth: 0)

        if let base = root["environments"] {
            draft.variables = bindings(base["data"], order: base["dataPropertyOrder"], report: &report, entity: collection, scope: "collection")
            for sub in sorted(base["subEnvironments"]?.array ?? []) {
                var document = EnvironmentDocument(name: sub["name"]?.text ?? "")
                let entity = ExportEntity(kind: .environment, id: document.id, name: document.name)
                document.variables = bindings(sub["data"], order: sub["dataPropertyOrder"], report: &report, entity: entity, scope: "environment")
                let confidential = Set(sub["confidentialKeys"]?.array?.compactMap(\.text) ?? [])
                draft.declaredSecrets.formUnion(document.variables.filter { confidential.contains($0.name) }.map(\.id))
                draft.environments.append(document)
            }
            let confidential = Set(base["confidentialKeys"]?.array?.compactMap(\.text) ?? [])
            draft.declaredSecrets.formUnion(draft.variables.filter { confidential.contains($0.name) }.map(\.id))
            if type == "environment.insomnia.rest/5.0" && draft.environments.isEmpty && !draft.variables.isEmpty {
                // A global environment file: its base becomes one environment.
                draft.environments = [EnvironmentDocument(name: base["name"]?.text ?? draft.name, variables: draft.variables)]
                draft.variables = []
            }
        }
        return draft
    }
}
