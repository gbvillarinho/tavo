import Foundation

/// Postman Collection v2.0.0 and v2.1.0 (schema.getpostman.com), and Postman environment and globals
/// files. v2.0 writes authentication parameters as an object, v2.1 as a list of `{key, value}`; both are read.
enum PostmanImport {
    static func collection(_ root: ImportValue, schema: String, report: inout ExportReport) throws(ImportError) -> ImportDraft {
        let version: String
        if schema.contains("v2.1") { version = "v2.1.0" }
        else if schema.contains("v2.0") { version = "v2.0.0" }
        else { throw .unsupported("This Postman collection schema (\(schema)) is not supported. In Postman, export the collection as v2.1.") }

        let info = root["info"]
        var draft = ImportDraft(name: info?["name"]?.text ?? "Postman Collection", formatTitle: "Postman Collection \(version)")
        draft.description = ImportText.description(info?["description"])
        let entity = ExportEntity(kind: .collection, id: UUID(), name: draft.name)
        draft.variables = variables(root["variable"], declared: &draft.declaredSecrets, report: &report, entity: entity, scope: "collection")
        draft.auth = auth(root["auth"], missing: .none)
        if hasScripts(root["event"]) { report.scripts(entity) }
        draft.items = try items(root["item"], report: &report, depth: 0)
        return draft
    }

    static func environment(_ root: ImportValue, name: String, report: inout ExportReport) -> ImportDraft {
        let isGlobals = root["_postman_variable_scope"]?.string == "globals"
        let environmentName = root["name"]?.text ?? (isGlobals ? "Postman Globals" : name)
        var draft = ImportDraft(name: environmentName, formatTitle: isGlobals ? "Postman globals" : "Postman environment")
        var document = EnvironmentDocument(name: environmentName)
        let entity = ExportEntity(kind: .environment, id: document.id, name: environmentName)
        if isGlobals {
            report.add("globals", .info, entity, "Postman globals are imported as an environment of the collection you choose.")
        }
        for value in root["values"]?.array ?? [] {
            guard let key = value["key"]?.text else { continue }
            let binding = VariableBinding(name: key, value: .literal(ImportText.doubleBrace(value["value"]?.text ?? "", report: &report, entity: entity, field: "variable “\(key)”")),
                                          enabled: value["enabled"]?.bool ?? true)
            if value["type"]?.string == "secret" { draft.declaredSecrets.insert(binding.id) }
            document.variables.append(binding)
        }
        draft.environments = [document]
        return draft
    }

    private static func items(_ value: ImportValue?, report: inout ExportReport, depth: Int) throws(ImportError) -> [ImportNode] {
        guard depth < 64 else { throw .unsupported("The collection's folders are nested too deeply.") }
        var nodes: [ImportNode] = []
        for item in value?.array ?? [] {
            guard item.isObject else { continue }
            let name = item["name"]?.text ?? ""
            if item["item"] != nil || item["request"] == nil {
                var folder = ImportFolder(name: name)
                folder.description = ImportText.description(item["description"])
                folder.auth = auth(item["auth"], missing: .inherit)
                let entity = ExportEntity(kind: .folder, id: folder.id, name: name)
                if hasScripts(item["event"]) { report.scripts(entity) }
                if !(item["variable"]?.array ?? []).isEmpty {
                    report.add("folder-variables", .lossy, entity, field: "variables",
                               "Tavo has no folder variables yet; they were not imported.", remedy: "Add them as collection or environment variables.")
                }
                folder.items = try items(item["item"], report: &report, depth: depth + 1)
                nodes.append(.folder(folder))
            } else {
                nodes.append(.request(request(item, report: &report)))
            }
        }
        return nodes
    }

    private static func request(_ item: ImportValue, report: inout ExportReport) -> ImportRequest {
        var request = ImportRequest(name: item["name"]?.text ?? "", http: HTTPRequest())
        let entity = ExportEntity(kind: .request, id: request.id, name: request.name)
        func text(_ value: String, _ field: String) -> String { ImportText.doubleBrace(value, report: &report, entity: entity, field: field) }

        guard let source = item["request"] else { return request }
        if let url = source.string {
            // The short form: a request that is only a URL, sent with GET.
            let (base, query) = ImportText.splitQuery(text(url, "URL"))
            request.http.url = base
            request.http.query = query
            return request
        }
        request.description = ImportText.description(source["description"])
        request.http.method = source["method"]?.text ?? "GET"
        request.auth = auth(source["auth"], missing: .inherit)

        // Headers: a list of rows, or the legacy "Name: value" lines.
        if let lines = source["header"]?.string {
            request.http.headers = lines.split(whereSeparator: \.isNewline).compactMap { line in
                guard let colon = line.firstIndex(of: ":") else { return nil }
                return KeyValue(name: text(line[..<colon].trimmingCharacters(in: .whitespaces), "header"),
                                value: text(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces), "header"))
            }
        } else {
            request.http.headers = (source["header"]?.array ?? []).compactMap { row in
                guard let key = row["key"]?.text else { return nil }
                return KeyValue(name: text(key, "header"), value: text(row["value"]?.text ?? "", "header “\(key)”"), enabled: !(row["disabled"]?.bool ?? false))
            }
        }

        url(source["url"], into: &request.http, entity: entity, report: &report)
        request.http.body = body(source["body"], method: request.http.method, entity: entity, report: &report)

        if hasScripts(item["event"]) { report.scripts(entity) }
        if !(item["response"]?.array ?? []).isEmpty {
            report.add("saved-responses", .info, entity, field: "examples", "Saved example responses are not imported.")
        }
        if let behavior = item["protocolProfileBehavior"]?.members, !behavior.isEmpty {
            report.add("request-settings", .lossy, entity, field: "settings",
                       "Postman request settings (\(behavior.map(\.0).joined(separator: ", "))) are not imported; Tavo uses its own settings.")
        }
        return request
    }

    /// Postman keeps the query twice: in `raw` (enabled rows only) and in `query` (with disabled rows).
    /// The structured rows are used when present, so disabled and repeated parameters survive.
    private static func url(_ value: ImportValue?, into http: inout HTTPRequest, entity: ExportEntity, report: inout ExportReport) {
        func text(_ value: String, _ field: String) -> String { ImportText.doubleBrace(value, report: &report, entity: entity, field: field) }
        guard let value else { return }
        if let raw = value.string {
            let (base, query) = ImportText.splitQuery(text(raw, "URL"))
            http.url = base
            http.query = query
            return
        }
        var base: String
        if let raw = value["raw"]?.text {
            base = ImportText.splitQuery(raw).base
        } else {
            let host = (value["host"]?.array?.compactMap(\.text)).map { $0.joined(separator: ".") } ?? value["host"]?.text ?? ""
            let path = (value["path"]?.array?.compactMap { $0.text ?? $0["value"]?.text }).map { $0.joined(separator: "/") } ?? value["path"]?.text ?? ""
            base = (value["protocol"]?.text.map { "\($0)://" } ?? "") + host + (value["port"]?.text.map { ":\($0)" } ?? "") + (path.isEmpty ? "" : "/" + path)
        }
        base = text(base, "URL")
        let pathValues = (value["variable"]?.array ?? []).compactMap { variable -> (String, String)? in
            guard let key = variable["key"]?.text ?? variable["id"]?.text else { return nil }
            return (key, text(variable["value"]?.text ?? "", "path variable “\(key)”"))
        }
        http.url = ImportText.substitutePathVariables(base, values: pathValues, report: &report, entity: entity)
        if let rows = value["query"]?.array {
            http.query = rows.compactMap { row in
                guard let key = row["key"]?.text ?? (row["value"] != nil ? "" : nil) else { return nil }
                return KeyValue(name: text(key, "query parameter"), value: text(row["value"]?.text ?? "", "query parameter “\(key)”"), enabled: !(row["disabled"]?.bool ?? false))
            }
        } else if let raw = value["raw"]?.text {
            http.query = ImportText.splitQuery(text(raw, "URL")).query
        }
    }

    private static func body(_ value: ImportValue?, method: String, entity: ExportEntity, report: inout ExportReport) -> HTTPBody {
        guard let value, value["disabled"]?.bool != true, let mode = value["mode"]?.string else { return .none }
        func text(_ value: String) -> String { ImportText.doubleBrace(value, report: &report, entity: entity, field: "body") }
        switch mode {
        case "raw":
            let raw = value["raw"]?.text ?? ""
            let language = value["options"]?["raw"]?["language"]?.string ?? "text"
            return .text(text(raw), contentType: ImportText.contentType(forLanguage: language))
        case "urlencoded":
            let fields = (value["urlencoded"]?.array ?? []).compactMap { row -> KeyValue? in
                guard let key = row["key"]?.text else { return nil }
                return KeyValue(name: text(key), value: text(row["value"]?.text ?? ""), enabled: !(row["disabled"]?.bool ?? false))
            }
            return ImportText.formBody(fields, report: &report, entity: entity)
        case "graphql":
            let graphql = value["graphql"]
            report.add("graphql-as-json", .info, entity, field: "body", "The GraphQL query became the JSON body it is sent as.")
            return ImportText.graphQLBody(query: text(graphql?["query"]?.text ?? ""), variables: text(graphql?["variables"]?.text ?? ""))
        case "formdata":
            report.unsupportedBody("Multipart form", entity)
        case "file":
            report.unsupportedBody("File", entity)
        default:
            report.unsupportedBody("“\(mode)”", entity)
        }
        return .none
    }

    static func auth(_ value: ImportValue?, missing: ImportedAuth) -> ImportedAuth {
        guard let value, let type = value["type"]?.string else { return missing }
        // v2.1: [{key, value}]; v2.0: {key: value}.
        func parameter(_ key: String) -> String {
            let section = value[type]
            if let rows = section?.array { return rows.first { $0["key"]?.text == key }?["value"]?.text ?? "" }
            return section?[key]?.text ?? ""
        }
        switch type {
        case "noauth": return .none
        case "inherit": return .inherit
        case "bearer": return .bearer(token: parameter("token"), prefix: "Bearer")
        case "basic": return .basic(username: parameter("username"), password: parameter("password"))
        case "apikey":
            let key = parameter("key")
            return .apiKey(name: key.isEmpty ? "X-API-Key" : key, value: parameter("value"), inQuery: parameter("in") == "query")
        default:
            return .unsupported(authName(type))
        }
    }

    private static func authName(_ type: String) -> String {
        ["oauth2": "OAuth 2.0", "oauth1": "OAuth 1.0", "digest": "Digest", "awsv4": "AWS Signature", "hawk": "Hawk", "ntlm": "NTLM",
         "akamai": "Akamai EdgeGrid", "edgegrid": "Akamai EdgeGrid", "jwt": "JWT Bearer", "asap": "ASAP"][type] ?? "“\(type)”"
    }

    private static func hasScripts(_ events: ImportValue?) -> Bool {
        (events?.array ?? []).contains { event in
            let exec = event["script"]?["exec"]
            let lines = exec?.array?.compactMap(\.text) ?? exec?.text.map { [$0] } ?? []
            return lines.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
    }

    private static func variables(_ value: ImportValue?, declared: inout Set<UUID>, report: inout ExportReport, entity: ExportEntity, scope: String) -> [VariableBinding] {
        (value?.array ?? []).compactMap { row in
            guard let key = row["key"]?.text ?? row["id"]?.text else { return nil }
            let binding = VariableBinding(
                name: key, value: .literal(ImportText.doubleBrace(row["value"]?.text ?? "", report: &report, entity: entity, field: "\(scope) variable “\(key)”")),
                enabled: !(row["disabled"]?.bool ?? false), description: ImportText.description(row["description"])
            )
            if row["type"]?.string == "secret" { declared.insert(binding.id) }
            if !Template.isValidName(key) {
                report.add("variable-name", .lossy, entity, field: "\(scope) variable “\(key)”",
                           "“\(key)” is not a valid Tavo variable name, so requests can't refer to it.", remedy: "Rename it with letters, digits, “_”, “.” and “-”.")
            }
            return binding
        }
    }
}
