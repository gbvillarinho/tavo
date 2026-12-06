import Foundation

/// OpenAPI 3.0 and 3.1, and Swagger 2.0. Each operation becomes a request, grouped in a folder per first
/// tag, in document order. The server becomes `{{baseUrl}}` (one environment per server when there are
/// several), path parameters become `{{name}}` collection variables, and security schemes become headers
/// or query parameters that refer to secret variables without values. Only local `$ref`s are resolved;
/// nothing is fetched. Request bodies use the document's examples; schemas are not turned into samples.
enum OpenAPIImport {
    static let methods = ["get", "put", "post", "delete", "options", "head", "patch", "trace"]

    static func document(_ root: ImportValue, name: String, report: inout ExportReport) throws(ImportError) -> ImportDraft {
        let isSwagger = root["swagger"] != nil
        let version = (isSwagger ? root["swagger"] : root["openapi"])?.text ?? ""
        if isSwagger ? version != "2.0" : !(version.hasPrefix("3.0") || version.hasPrefix("3.1")) {
            throw .unsupported("\(isSwagger ? "Swagger" : "OpenAPI") \(version) is not supported. Tavo imports OpenAPI 3.0 and 3.1, and Swagger 2.0.")
        }
        let info = root["info"]
        var draft = ImportDraft(name: info?["title"]?.text ?? name, formatTitle: isSwagger ? "Swagger 2.0" : "OpenAPI \(version)")
        draft.description = info?["description"]?.text ?? ""
        let collection = ExportEntity(kind: .collection, id: UUID(), name: draft.name)
        var resolver = References(root: root)

        // Servers → baseUrl.
        let servers: [(url: String, label: String)]
        if isSwagger {
            let scheme = root["schemes"]?.array?.first?.text ?? "https"
            servers = root["host"]?.text.map { [("\(scheme)://\($0)\(root["basePath"]?.text ?? "")", $0)] } ?? []
        } else {
            servers = (root["servers"]?.array ?? []).compactMap { server in
                guard var url = server["url"]?.text else { return nil }
                for (variable, definition) in server["variables"]?.members ?? [] {
                    url = url.replacingOccurrences(of: "{\(variable)}", with: definition["default"]?.text ?? "")
                }
                return (url, server["description"]?.text ?? url)
            }
        }
        if let first = servers.first {
            if !first.url.contains("://") {
                report.add("relative-server", .lossy, collection, field: "baseUrl",
                           "The server URL “\(first.url)” is relative to where the document is hosted, which Tavo doesn't know.", remedy: "Set baseUrl to the full server address.")
            }
            draft.variables.append(VariableBinding(name: "baseUrl", value: .literal(Template.literal(first.url))))
            if servers.count > 1 {
                draft.environments = servers.map { EnvironmentDocument(name: $0.label, variables: [VariableBinding(name: "baseUrl", value: .literal(Template.literal($0.url)))]) }
            }
        } else {
            draft.variables.append(VariableBinding(name: "baseUrl", value: .literal("")))
            report.add("no-server", .lossy, collection, field: "baseUrl", "The document names no server.", remedy: "Set the baseUrl variable.")
        }

        // Security schemes → rows referring to secret variables.
        let schemes = (isSwagger ? root["securityDefinitions"] : root["components"]?["securitySchemes"])?.members ?? []
        var schemeRows: [String: (row: KeyValue, inQuery: Bool)] = [:]
        var secretNames: [String] = []
        for (key, raw) in schemes {
            let scheme = resolver.resolve(raw, report: &report, entity: collection) ?? raw
            let variable = Template.variableName(for: key, avoiding: Set(draft.variables.map(\.name) + secretNames))
            switch (scheme["type"]?.string, scheme["scheme"]?.string?.lowercased(), scheme["in"]?.string) {
            case ("http", "bearer", _), ("oauth2", _, _), ("openIdConnect", _, _):
                schemeRows[key] = (KeyValue(name: "Authorization", value: "Bearer {{\(variable)}}"), false)
                if scheme["type"]?.string != "http" {
                    report.add("auth-token", .lossy, collection, field: "security scheme “\(key)”",
                               "Tavo can't run the OAuth flow; requests send “Bearer {{\(variable)}}”, so set that secret to an access token.")
                }
            case ("http", "basic", _), ("basic", _, _):
                schemeRows[key] = (KeyValue(name: "Authorization", value: "Basic {{\(variable)}}"), false)
            case ("apiKey", _, "header"):
                schemeRows[key] = (KeyValue(name: scheme["name"]?.text ?? key, value: "{{\(variable)}}"), false)
            case ("apiKey", _, "query"):
                schemeRows[key] = (KeyValue(name: scheme["name"]?.text ?? key, value: "{{\(variable)}}"), true)
            default:
                report.add("auth-unsupported", .lossy, collection, field: "security scheme “\(key)”", "This security scheme is not supported; requests that use it are imported without it.")
                continue
            }
            secretNames.append(variable)
            let description = scheme["type"]?.string == "http" && scheme["scheme"]?.string?.lowercased() == "basic" ? "Base64 of user:password" : "Imported security scheme “\(key)”"
            draft.variables.append(VariableBinding(name: variable, value: .secret, description: description))
        }
        let defaultSecurity = root["security"]?.array

        // Paths → requests, grouped by first tag.
        var folders: [(name: String, folder: ImportFolder)] = []
        let tagDescriptions = Dictionary((root["tags"]?.array ?? []).compactMap { tag in tag["name"]?.text.map { ($0, tag["description"]?.text ?? "") } }, uniquingKeysWith: { a, _ in a })
        for tag in root["tags"]?.array?.compactMap({ $0["name"]?.text }) ?? [] where !folders.contains(where: { $0.name == tag }) {
            var folder = ImportFolder(name: tag)
            folder.description = tagDescriptions[tag] ?? ""
            folders.append((tag, folder))
        }
        var rootRequests: [ImportNode] = []
        var pathVariables: [String: String] = [:]
        var pathVariableOrder: [String] = []
        for (path, rawItem) in root["paths"]?.members ?? [] {
            guard let item = resolver.resolve(rawItem, report: &report, entity: collection) else { continue }
            let shared = item["parameters"]?.array ?? []
            for method in methods {
                guard let operation = item[method] else { continue }
                var request = ImportRequest(name: operation["summary"]?.text ?? operation["operationId"]?.text ?? "\(method.uppercased()) \(path)", http: HTTPRequest(method: method.uppercased()))
                let entity = ExportEntity(kind: .request, id: request.id, name: request.name)
                request.description = operation["description"]?.text ?? ""
                if operation["deprecated"]?.bool == true { request.description = (request.description.isEmpty ? "" : request.description + "\n\n") + "Deprecated." }

                // Operation parameters override path-item ones with the same name and location.
                var parameters: [ImportValue] = []
                for raw in shared + (operation["parameters"]?.array ?? []) {
                    guard let parameter = resolver.resolve(raw, report: &report, entity: entity) else { continue }
                    parameters.removeAll { $0["name"]?.text == parameter["name"]?.text && $0["in"]?.text == parameter["in"]?.text }
                    parameters.append(parameter)
                }
                var url = "{{baseUrl}}" + Template.literal(path)
                var formFields: [KeyValue] = []
                for parameter in parameters {
                    let name = parameter["name"]?.text ?? ""
                    let example = exampleText(parameter, resolver: &resolver, report: &report, entity: entity)
                    switch parameter["in"]?.string {
                    case "path":
                        if Template.isValidName(name) {
                            url = url.replacingOccurrences(of: "{\(name)}", with: "{{\(name)}}")
                            if pathVariables[name] == nil { pathVariableOrder.append(name) }
                            if (pathVariables[name] ?? "").isEmpty { pathVariables[name] = example ?? "" }
                        } else {
                            report.add("path-parameter", .lossy, entity, field: "path parameter “\(name)”",
                                       "“\(name)” can't be a Tavo variable name, so it stays as text in the URL.")
                        }
                    case "query":
                        request.http.query.append(KeyValue(name: name, value: Template.literal(example ?? ""), enabled: parameter["required"]?.bool == true || example != nil))
                    case "header":
                        request.http.headers.append(KeyValue(name: name, value: Template.literal(example ?? ""), enabled: parameter["required"]?.bool == true || example != nil))
                    case "formData":
                        if parameter["type"]?.string == "file" { report.unsupportedBody("File upload", entity) }
                        else { formFields.append(KeyValue(name: name, value: example ?? "", enabled: true)) }
                    case "body":
                        let consumes = (operation["consumes"] ?? root["consumes"])?.array?.compactMap(\.text).first ?? "application/json"
                        let schema = parameter["schema"].flatMap { resolver.resolve($0, report: &report, entity: entity) }
                        if let example = parameter["x-example"] ?? schema?["example"] {
                            request.http.body = .text(Template.literal(example.string ?? example.jsonText), contentType: consumes)
                        } else {
                            request.http.body = .text("", contentType: consumes)
                            report.add("no-example", .info, entity, field: "body", "The document has no example body, so the body is empty.")
                        }
                    case "cookie":
                        report.add("cookie-parameter", .lossy, entity, field: "cookie “\(name)”", "Cookie parameters are not imported.", remedy: "Add a Cookie header if the API needs it.")
                    default: break
                    }
                }
                if !formFields.isEmpty {
                    request.http.body = ImportText.formBody(formFields.map { KeyValue(name: Template.literal($0.name), value: Template.literal($0.value)) }, report: &report, entity: entity)
                }
                request.http.url = url
                if let body = operation["requestBody"] { requestBody(body, into: &request.http, resolver: &resolver, report: &report, entity: entity) }

                // Security: the first requirement the operation (or the document) lists.
                for requirement in (operation["security"]?.array ?? defaultSecurity ?? []).prefix(1) {
                    for (key, _) in requirement.members ?? [] {
                        guard let (row, inQuery) = schemeRows[key] else { continue }
                        if inQuery { request.http.query.append(row) } else { request.http.headers.append(row) }
                    }
                }
                if operation["callbacks"] != nil { report.add("callbacks", .info, entity, "Callbacks are not imported.") }

                let node = ImportNode.request(request)
                if let tag = operation["tags"]?.array?.first?.text {
                    if let index = folders.firstIndex(where: { $0.name == tag }) { folders[index].folder.items.append(node) }
                    else { var folder = ImportFolder(name: tag); folder.items = [node]; folders.append((tag, folder)) }
                } else {
                    rootRequests.append(node)
                }
            }
        }
        draft.items = folders.filter { !$0.folder.items.isEmpty }.map { .folder($0.folder) } + rootRequests
        draft.variables.insert(contentsOf: pathVariableOrder.map { VariableBinding(name: $0, value: .literal(Template.literal(pathVariables[$0] ?? ""))) }, at: 1)
        if root["webhooks"] != nil { report.add("webhooks", .info, collection, "Webhooks are not imported.") }
        return draft
    }

    private static func requestBody(_ raw: ImportValue, into http: inout HTTPRequest, resolver: inout References, report: inout ExportReport, entity: ExportEntity) {
        guard let body = resolver.resolve(raw, report: &report, entity: entity), let content = body["content"]?.members, !content.isEmpty else { return }
        let preferred = content.first { $0.0.lowercased().contains("json") }
            ?? content.first { $0.0 == "application/x-www-form-urlencoded" }
            ?? content.first { $0.0.hasPrefix("text/") || $0.0.contains("xml") }
            ?? content[0]
        let (mediaType, media) = preferred
        if content.count > 1 {
            report.add("media-types", .info, entity, field: "body", "The body accepts \(content.count) media types; “\(mediaType)” was used.")
        }
        if mediaType.hasPrefix("multipart/") { report.unsupportedBody("Multipart form", entity); return }
        let schema = media["schema"].flatMap { resolver.resolve($0, report: &report, entity: entity) }
        let example = media["example"]
            ?? media["examples"]?.members?.first.flatMap { resolver.resolve($0.1, report: &report, entity: entity)?["value"] }
            ?? schema?["example"]
        guard let example else {
            http.body = .text("", contentType: mediaType)
            report.add("no-example", .info, entity, field: "body", "The document has no example body, so the body is empty.")
            return
        }
        if mediaType == "application/x-www-form-urlencoded", let fields = example.members {
            http.body = ImportText.formBody(fields.map { KeyValue(name: Template.literal($0.0), value: Template.literal($0.1.text ?? $0.1.jsonText)) }, report: &report, entity: entity)
            return
        }
        http.body = .text(Template.literal(example.string ?? example.jsonText), contentType: mediaType)
    }

    private static func exampleText(_ parameter: ImportValue, resolver: inout References, report: inout ExportReport, entity: ExportEntity) -> String? {
        let schema = parameter["schema"].flatMap { resolver.resolve($0, report: &report, entity: entity) }
        // Fallbacks in priority order. Kept as separate steps: one long `??` chain exceeds the
        // type-checker's time limit on Swift 6.2.
        var value: ImportValue? = parameter["example"] ?? parameter["x-example"]
        if value == nil, let first = parameter["examples"]?.members?.first {
            value = resolver.resolve(first.1, report: &report, entity: entity)?["value"]
        }
        if value == nil { value = schema?["example"] ?? schema?["default"] ?? parameter["default"] }
        if value == nil { value = schema?["enum"]?.array?.first ?? parameter["enum"]?.array?.first }
        guard let value, value != ImportValue.null else { return nil }
        return value.text ?? value.jsonText
    }

    /// Local `$ref` resolution (`#/…` JSON pointers) with cycle and depth limits. External references are
    /// reported and left unresolved: Tavo never fetches during import.
    struct References {
        let root: ImportValue
        private var reported = Set<String>()

        init(root: ImportValue) { self.root = root }

        mutating func resolve(_ value: ImportValue, report: inout ExportReport, entity: ExportEntity) -> ImportValue? {
            var current = value
            var seen = Set<String>()
            while let reference = current["$ref"]?.string {
                guard reference.hasPrefix("#/") else {
                    if reported.insert(reference).inserted {
                        report.add("external-reference", .lossy, entity, field: reference,
                                   "References to other files or URLs are not followed; the referenced part is left out.")
                    }
                    return nil
                }
                guard seen.insert(reference).inserted, seen.count <= 32 else {
                    report.add("circular-reference", .lossy, entity, field: reference, "The reference is circular, so it was left out.")
                    return nil
                }
                var target: ImportValue? = root
                for token in reference.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false) {
                    let key = token.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                    let decoded = key.removingPercentEncoding ?? key
                    if let array = target?.array, let index = Int(decoded) { target = array.indices.contains(index) ? array[index] : nil }
                    else { target = target?[decoded] }
                }
                guard let target else {
                    report.add("missing-reference", .lossy, entity, field: reference, "The reference points to nothing in the document, so it was left out.")
                    return nil
                }
                current = target
            }
            return current
        }
    }
}
