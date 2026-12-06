import Foundation

/// Bruno collection folders, in both layouts Bruno 4.4.0 reads and writes (verified with fixtures generated
/// by Bruno's own `@usebruno/filestore`, see `scripts/interop/bruno-fixtures.js`):
/// - classic: `bruno.json`, `collection.bru`, `folder.bru`, request `.bru` files, `environments/*.bru`;
/// - OpenCollection 1.0.0: `opencollection.yml`, `folder.yml`, request `.yml` files, `environments/*.yml`.
/// Bruno lists folders before requests, each ordered by `seq`. Environments are named after their file.
enum BrunoImport {
    static func collection(_ root: URL, report: inout ExportReport) throws(ImportError) -> ImportDraft {
        let isYAML = ["opencollection.yml", "opencollection.yaml"].contains { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
        var draft = ImportDraft(name: root.lastPathComponent, formatTitle: isYAML ? "Bruno OpenCollection 1.0.0" : "Bruno collection (.bru)")
        let collection = ExportEntity(kind: .collection, id: UUID(), name: draft.name)
        let (files, folders) = try ImportInput.listDirectory(root, report: &report, entity: collection)
        let fileSet = Set(files)

        if isYAML {
            let name = fileSet.contains("opencollection.yml") ? "opencollection.yml" : "opencollection.yaml"
            let document = try yaml(root, name)
            if let version = document["opencollection"]?.text, !version.hasPrefix("1.") {
                throw .unsupported("OpenCollection \(version) is not supported; Tavo reads version 1.0.0.")
            }
            draft.name = document["info"]?["name"]?.text ?? draft.name
            draft.description = docs(document["docs"])
            let settings = document["request"]
            draft.headers = headers(settings?["headers"], report: &report, entity: collection)
            draft.auth = auth(settings?["auth"], missing: .none)
            draft.variables = variables(settings?["variables"], report: &report, entity: collection, scope: "collection").bindings
            if settings?["scripts"] != nil { report.scripts(collection) }
        } else {
            if fileSet.contains("bruno.json") {
                let config = try ImportValue.parse(ImportInput.readFile(root.appendingPathComponent("bruno.json")))
                draft.name = config["name"]?.text ?? draft.name
                if let type = config["type"]?.string, type != "collection" { throw .unsupported("This bruno.json describes a \(type), not a collection.") }
            }
            if fileSet.contains("collection.bru") {
                let blocks = try BruFile(ImportInput.readFile(root.appendingPathComponent("collection.bru")), path: "collection.bru")
                draft.description = blocks.text("docs") ?? ""
                draft.headers = blocks.rows("headers").map { KeyValue(name: text($0.name, &report, collection), value: text($0.value, &report, collection), enabled: $0.enabled) }
                draft.auth = bruAuth(blocks, mode: blocks.value("auth", "mode") ?? "none", report: &report, entity: collection)
                draft.variables = blocks.rows("vars:pre-request").map {
                    VariableBinding(name: $0.name, value: .literal(text($0.value, &report, collection)), enabled: $0.enabled)
                }
                if blocks.has(prefix: "script:") || blocks.has("tests") { report.scripts(collection) }
                if blocks.has("vars:post-response") { report.add("response-variables", .lossy, collection, field: "variables", "Variables set from responses are not imported.") }
            }
        }

        // Environments are read only from `environments/`, by file name.
        let environmentSuffix = isYAML ? ".yml" : ".bru"
        for path in files where path.hasPrefix("environments/") && path.split(separator: "/").count == 2 && path.hasSuffix(environmentSuffix) {
            let name = String(path.dropFirst("environments/".count).dropLast(environmentSuffix.count))
            var document = EnvironmentDocument(name: name)
            let entity = ExportEntity(kind: .environment, id: document.id, name: name)
            if isYAML {
                let (bindings, secrets) = variables(try yaml(root, path)["variables"], report: &report, entity: entity, scope: "environment")
                document.variables = bindings
                draft.declaredSecrets.formUnion(secrets)
            } else {
                let blocks = try BruFile(ImportInput.readFile(root.appendingPathComponent(path)), path: path)
                document.variables = blocks.rows("vars").map { VariableBinding(name: $0.name, value: .literal(text($0.value, &report, entity)), enabled: $0.enabled) }
                // Secret values live in Bruno's app storage, never in the file: they become secrets without a value.
                document.variables += blocks.list("vars:secret").map { VariableBinding(name: $0, value: .secret) }
            }
            draft.environments.append(document)
        }
        draft.environments.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        let folderSet = Set(folders)
        func items(in directory: String) throws(ImportError) -> [ImportNode] {
            var folderNodes: [(seq: Int, name: String, node: ImportNode)] = []
            var requestNodes: [(seq: Int, name: String, node: ImportNode)] = []
            let prefix = directory.isEmpty ? "" : directory + "/"
            for folder in folders where folder.hasPrefix(prefix) && !folder.dropFirst(prefix.count).contains("/") {
                if directory.isEmpty && folder == "environments" { continue }
                var node = ImportFolder(name: String(folder.dropFirst(prefix.count)))
                let entity = ExportEntity(kind: .folder, id: node.id, name: node.name)
                var seq = Int.max
                let metadata = folder + (isYAML ? "/folder.yml" : "/folder.bru")
                if fileSet.contains(metadata) {
                    if isYAML {
                        let document = try yaml(root, metadata)
                        node.name = document["info"]?["name"]?.text ?? node.name
                        seq = document["info"]?["seq"]?.int ?? seq
                        node.description = docs(document["docs"])
                        let settings = document["request"]
                        node.headers = headers(settings?["headers"], report: &report, entity: entity)
                        node.auth = auth(settings?["auth"], missing: .inherit)
                        if !(settings?["variables"]?.array ?? []).isEmpty { folderVariables(&report, entity) }
                        if settings?["scripts"] != nil { report.scripts(entity) }
                    } else {
                        let blocks = try BruFile(ImportInput.readFile(root.appendingPathComponent(metadata)), path: metadata)
                        node.name = blocks.value("meta", "name") ?? node.name
                        seq = blocks.value("meta", "seq").flatMap { Int($0) } ?? seq
                        node.description = blocks.text("docs") ?? ""
                        node.headers = blocks.rows("headers").map { KeyValue(name: text($0.name, &report, entity), value: text($0.value, &report, entity), enabled: $0.enabled) }
                        node.auth = bruAuth(blocks, mode: blocks.value("auth", "mode") ?? "inherit", report: &report, entity: entity)
                        if !blocks.rows("vars:pre-request").isEmpty { folderVariables(&report, entity) }
                        if blocks.has(prefix: "script:") || blocks.has("tests") { report.scripts(entity) }
                    }
                }
                node.items = try items(in: folder)
                folderNodes.append((seq, node.name, .folder(node)))
            }
            for file in files where file.hasPrefix(prefix) && !file.dropFirst(prefix.count).contains("/") {
                let name = String(file.dropFirst(prefix.count))
                guard name.hasSuffix(isYAML ? ".yml" : ".bru") || (isYAML && name.hasSuffix(".yaml")),
                      !["folder.yml", "folder.bru", "collection.bru", "opencollection.yml", "opencollection.yaml"].contains(name),
                      !(directory.isEmpty && folderSet.contains("environments") && file.hasPrefix("environments/"))
                else { continue }
                let parsed = isYAML ? try yamlRequest(root, file, report: &report) : try bruRequest(root, file, report: &report)
                if let parsed { requestNodes.append((parsed.seq, parsed.request.name, .request(parsed.request))) }
            }
            let ordered = { (a: (seq: Int, name: String, node: ImportNode), b: (seq: Int, name: String, node: ImportNode)) in
                a.seq != b.seq ? a.seq < b.seq : a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            return folderNodes.sorted(by: ordered).map(\.node) + requestNodes.sorted(by: ordered).map(\.node)
        }
        draft.items = try items(in: "")
        return draft
    }

    private static func folderVariables(_ report: inout ExportReport, _ entity: ExportEntity) {
        report.add("folder-variables", .lossy, entity, field: "variables",
                   "Tavo has no folder variables yet; they were not imported.", remedy: "Add them as collection or environment variables.")
    }

    private static func text(_ value: String, _ report: inout ExportReport, _ entity: ExportEntity, field: String = "value") -> String {
        ImportText.doubleBrace(value, report: &report, entity: entity, field: field)
    }

    private static func yaml(_ root: URL, _ path: String) throws(ImportError) -> ImportValue {
        do {
            return try ImportValue.parse(ImportInput.readFile(root.appendingPathComponent(path)))
        } catch .malformed(let reason) {
            throw .malformed("\(path): \(reason)")
        }
    }

    private static func docs(_ value: ImportValue?) -> String { ImportText.description(value) }

    // MARK: OpenCollection YAML

    private static func headers(_ value: ImportValue?, report: inout ExportReport, entity: ExportEntity) -> [KeyValue] {
        (value?.array ?? []).compactMap { row in
            guard let name = row["name"]?.text else { return nil }
            return KeyValue(name: text(name, &report, entity, field: "header"), value: text(row["value"]?.text ?? "", &report, entity, field: "header “\(name)”"),
                            enabled: !(row["disabled"]?.bool ?? false))
        }
    }

    /// Variables, and the ids of those marked secret (whose values Bruno keeps outside the file).
    private static func variables(_ value: ImportValue?, report: inout ExportReport, entity: ExportEntity, scope: String) -> (bindings: [VariableBinding], secrets: Set<UUID>) {
        var secrets = Set<UUID>()
        let bindings = (value?.array ?? []).compactMap { row -> VariableBinding? in
            guard let name = row["name"]?.text else { return nil }
            let enabled = !(row["disabled"]?.bool ?? false)
            let description = ImportText.description(row["description"])
            if row["secret"]?.bool == true {
                let binding = VariableBinding(name: name, value: row["value"]?.text.map { .literal($0) } ?? .secret, enabled: enabled, description: description)
                secrets.insert(binding.id)
                return binding
            }
            // A typed value is `{type, data}`.
            let raw = row["value"]?.text ?? row["value"]?["data"]?.text ?? ""
            return VariableBinding(name: name, value: .literal(text(raw, &report, entity, field: "\(scope) variable “\(name)”")), enabled: enabled, description: description)
        }
        return (bindings, secrets)
    }

    private static func auth(_ value: ImportValue?, missing: ImportedAuth) -> ImportedAuth {
        guard let value else { return missing }
        if value.string == "inherit" { return .inherit }
        guard let type = value["type"]?.string else { return missing }
        switch type {
        case "none": return .none
        case "inherit": return .inherit
        case "bearer": return .bearer(token: value["token"]?.text ?? "", prefix: "Bearer")
        case "basic": return .basic(username: value["username"]?.text ?? "", password: value["password"]?.text ?? "")
        case "apikey":
            let placement = value["placement"]?.string ?? "header"
            return .apiKey(name: value["key"]?.text ?? "", value: value["value"]?.text ?? "", inQuery: placement == "query" || placement == "queryparams")
        default: return .unsupported(authName(type))
        }
    }

    private static func authName(_ type: String) -> String {
        ["oauth2": "OAuth 2.0", "oauth1": "OAuth 1.0", "digest": "Digest", "awsv4": "AWS Signature", "ntlm": "NTLM", "wsse": "WSSE",
         "akamai-edgegrid": "Akamai EdgeGrid"][type] ?? "“\(type)”"
    }

    private static func yamlRequest(_ root: URL, _ path: String, report: inout ExportReport) throws(ImportError) -> (seq: Int, request: ImportRequest)? {
        let document = try yaml(root, path)
        let info = document["info"]
        let type = info?["type"]?.string ?? "http"
        var request = ImportRequest(name: info?["name"]?.text ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, http: HTTPRequest())
        let entity = ExportEntity(kind: .request, id: request.id, name: request.name)
        guard let section = type == "http" ? document["http"] : type == "graphql" ? document["graphql"] : nil else {
            report.add("protocol-unsupported", .lossy, entity, field: path, "\(type) requests are not supported yet, so this request was not imported.")
            return nil
        }
        request.description = docs(document["docs"]) .isEmpty ? ImportText.description(info?["description"]) : docs(document["docs"])
        request.http.method = section["method"]?.text ?? (type == "graphql" ? "POST" : "GET")
        request.http.headers = headers(section["headers"], report: &report, entity: entity)
        request.auth = auth(section["auth"], missing: .none)
        let params = (section["params"]?.array ?? []).map { row in
            (row["name"]?.text ?? "", row["value"]?.text ?? "", row["type"]?.string ?? "query", !(row["disabled"]?.bool ?? false))
        }
        setURL(text(section["url"]?.text ?? "", &report, entity, field: "URL"),
               query: params.filter { $0.2 == "query" }.map { KeyValue(name: text($0.0, &report, entity), value: text($0.1, &report, entity), enabled: $0.3) },
               path: params.filter { $0.2 == "path" }.map { ($0.0, text($0.1, &report, entity)) },
               into: &request.http, report: &report, entity: entity)

        let body = section["body"]
        if type == "graphql" {
            request.http.body = ImportText.graphQLBody(query: text(body?["query"]?.text ?? "", &report, entity, field: "body"),
                                                      variables: text(body?["variables"]?.text ?? "", &report, entity, field: "body"))
        } else if let kind = body?["type"]?.string {
            switch kind {
            case "json", "text", "xml", "sparql":
                request.http.body = .text(text(body?["data"]?.text ?? "", &report, entity, field: "body"), contentType: ImportText.contentType(forLanguage: kind))
            case "form-urlencoded":
                let fields = (body?["data"]?.array ?? []).map {
                    KeyValue(name: text($0["name"]?.text ?? "", &report, entity), value: text($0["value"]?.text ?? "", &report, entity), enabled: !($0["disabled"]?.bool ?? false))
                }
                request.http.body = ImportText.formBody(fields, report: &report, entity: entity)
            case "multipart-form": report.unsupportedBody("Multipart form", entity)
            case "file": report.unsupportedBody("File", entity)
            case "none": break
            default: report.unsupportedBody("“\(kind)”", entity)
            }
        }
        let runtime = document["runtime"]
        if runtime?["scripts"] != nil { report.scripts(entity) }
        if runtime?["assertions"] != nil { report.scripts(entity, kind: "Assertions") }
        if runtime?["variables"] != nil || runtime?["actions"] != nil {
            report.add("request-variables", .lossy, entity, field: "variables", "Request variables are not imported.")
        }
        if !(document["examples"]?.array ?? []).isEmpty { report.add("saved-responses", .info, entity, field: "examples", "Saved examples are not imported.") }
        return (info?["seq"]?.int ?? Int.max, request)
    }

    /// Bruno sends `url` as written and shows `params` beside it. The query rows are taken from `params`
    /// (which keeps disabled rows) when its enabled rows match the URL; otherwise the URL wins.
    private static func setURL(_ url: String, query: [KeyValue], path: [(String, String)], into http: inout HTTPRequest, report: inout ExportReport, entity: ExportEntity) {
        let (base, urlQuery) = ImportText.splitQuery(url)
        let enabled = query.filter(\.enabled)
        http.url = ImportText.substitutePathVariables(base, values: path, report: &report, entity: entity)
        http.query = enabled == urlQuery ? query : urlQuery + query.filter { !$0.enabled }
    }

    // MARK: Classic .bru

    private static func bruRequest(_ root: URL, _ path: String, report: inout ExportReport) throws(ImportError) -> (seq: Int, request: ImportRequest)? {
        let blocks = try BruFile(ImportInput.readFile(root.appendingPathComponent(path)), path: path)
        let type = blocks.value("meta", "type") ?? "http"
        var request = ImportRequest(name: blocks.value("meta", "name") ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, http: HTTPRequest())
        let entity = ExportEntity(kind: .request, id: request.id, name: request.name)
        guard type == "http" || type == "graphql" else {
            report.add("protocol-unsupported", .lossy, entity, field: path, "\(type) requests are not supported yet, so this request was not imported.")
            return nil
        }
        let methods = ["get", "post", "put", "delete", "patch", "options", "head", "connect", "trace"]
        guard let method = methods.first(where: { blocks.has($0) }) else {
            report.add("unreadable-request", .lossy, entity, field: path, "The file has no method block, so it was not imported.")
            return nil
        }
        request.http.method = method.uppercased()
        request.description = blocks.text("docs") ?? ""
        request.http.headers = blocks.rows("headers").map { KeyValue(name: text($0.name, &report, entity), value: text($0.value, &report, entity), enabled: $0.enabled) }
        request.auth = bruAuth(blocks, mode: blocks.value(method, "auth") ?? "none", report: &report, entity: entity)
        setURL(text(blocks.value(method, "url") ?? "", &report, entity, field: "URL"),
               query: blocks.rows("params:query").map { KeyValue(name: text($0.name, &report, entity), value: text($0.value, &report, entity), enabled: $0.enabled) },
               path: blocks.rows("params:path").map { ($0.name, text($0.value, &report, entity)) },
               into: &request.http, report: &report, entity: entity)

        let mode = blocks.value(method, "body") ?? "none"
        switch mode {
        case "none": break
        case "json", "text", "xml", "sparql":
            request.http.body = .text(text(blocks.text("body:\(mode)") ?? "", &report, entity, field: "body"), contentType: ImportText.contentType(forLanguage: mode))
        case "formUrlEncoded":
            let fields = blocks.rows("body:form-urlencoded").map { KeyValue(name: text($0.name, &report, entity), value: text($0.value, &report, entity), enabled: $0.enabled) }
            request.http.body = ImportText.formBody(fields, report: &report, entity: entity)
        case "graphql":
            request.http.body = ImportText.graphQLBody(query: text(blocks.text("body:graphql") ?? "", &report, entity, field: "body"),
                                                      variables: text(blocks.text("body:graphql:vars") ?? "", &report, entity, field: "body"))
            report.add("graphql-as-json", .info, entity, field: "body", "The GraphQL query became the JSON body it is sent as.")
        case "multipartForm": report.unsupportedBody("Multipart form", entity)
        case "file": report.unsupportedBody("File", entity)
        default: report.unsupportedBody("“\(mode)”", entity)
        }
        if blocks.has(prefix: "script:") || blocks.has("tests") { report.scripts(entity) }
        if blocks.has("assert") { report.scripts(entity, kind: "Assertions") }
        if blocks.has(prefix: "vars:") { report.add("request-variables", .lossy, entity, field: "variables", "Request variables are not imported.") }
        if blocks.has(prefix: "example") { report.add("saved-responses", .info, entity, field: "examples", "Saved examples are not imported.") }
        return (blocks.value("meta", "seq").flatMap { Int($0) } ?? Int.max, request)
    }

    private static func bruAuth(_ blocks: BruFile, mode: String, report: inout ExportReport, entity: ExportEntity) -> ImportedAuth {
        func value(_ key: String) -> String { text(blocks.value("auth:\(mode)", key) ?? "", &report, entity, field: "authentication") }
        switch mode {
        case "none": return .none
        case "inherit": return .inherit
        case "bearer": return .bearer(token: value("token"), prefix: "Bearer")
        case "basic": return .basic(username: value("username"), password: value("password"))
        case "apikey": return .apiKey(name: value("key"), value: value("value"), inQuery: value("placement") == "queryparams")
        default: return .unsupported(authName(mode))
        }
    }
}

/// The blocks of a `.bru` file: `name { key: value }` dictionaries (with `~` for disabled rows and
/// `'''` multi-line values), `name { text }` text blocks indented by two spaces, and `name [ items ]` lists.
struct BruFile {
    struct Row: Equatable {
        var name: String
        var value: String
        var enabled: Bool
    }

    private var blocks: [(name: String, lines: [String], isList: Bool)] = []

    init(_ text: String, path: String) throws(ImportError) {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            index += 1
            if line.isEmpty { continue }
            let isList = line.hasSuffix(" [")
            guard line.hasSuffix(" {") || isList else { throw .malformed("\(path): unexpected text on line \(index).") }
            let name = String(line.dropLast(2)).trimmingCharacters(in: .whitespaces)
            var body: [String] = []
            var closed = false
            while index < lines.count {
                let current = lines[index]
                index += 1
                if current == (isList ? "]" : "}") { closed = true; break }
                body.append(current)
            }
            guard closed else { throw .malformed("\(path): the block “\(name)” is not closed.") }
            blocks.append((name, body, isList))
        }
    }

    func has(_ name: String) -> Bool { blocks.contains { $0.name == name } }
    func has(prefix: String) -> Bool { blocks.contains { $0.name.hasPrefix(prefix) } }

    /// A text block's content with its two-space indentation removed.
    func text(_ name: String) -> String? {
        guard let block = blocks.first(where: { $0.name == name }) else { return nil }
        return block.lines.map { $0.hasPrefix("  ") ? String($0.dropFirst(2)) : $0 }.joined(separator: "\n")
            .trimmingCharacters(in: .newlines)
    }

    func rows(_ name: String) -> [Row] {
        guard let block = blocks.first(where: { $0.name == name }) else { return [] }
        var rows: [Row] = []
        var index = 0
        while index < block.lines.count {
            let line = block.lines[index].trimmingCharacters(in: .whitespaces)
            index += 1
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { continue }
            var key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            let enabled = !key.hasPrefix("~")
            if !enabled { key.removeFirst() }
            if value == "'''" {
                // Multi-line value, closed by a line with only '''; content is indented by four spaces.
                var parts: [String] = []
                while index < block.lines.count, block.lines[index].trimmingCharacters(in: .whitespaces) != "'''" {
                    let part = block.lines[index]
                    parts.append(part.hasPrefix("    ") ? String(part.dropFirst(4)) : part.trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                index += 1
                value = parts.joined(separator: "\n")
            }
            rows.append(Row(name: key, value: value, enabled: enabled))
        }
        return rows
    }

    func value(_ block: String, _ key: String) -> String? {
        rows(block).first { $0.name == key && $0.enabled }?.value
    }

    func list(_ name: String) -> [String] {
        guard let block = blocks.first(where: { $0.name == name && $0.isList }) else { return [] }
        return block.lines.flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
