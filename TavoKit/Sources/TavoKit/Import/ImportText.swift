import Foundation

/// Text conversions shared by the readers: reference syntaxes, URLs and form bodies.
enum ImportText {
    /// Postman and Bruno references are `{{name}}` like Tavo's. Their dynamic values that have a Tavo
    /// equivalent are renamed; other names are reported, because Tavo would block or send them literally.
    static func doubleBrace(_ text: String, report: inout ExportReport, entity: ExportEntity, field: String) -> String {
        guard text.contains("{{") else { return text }
        var result = ""
        var rest = Substring(text)
        while let open = rest.range(of: "{{") {
            result += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].range(of: "}}") else {
                result += rest[open.lowerBound...]
                return result
            }
            let inner = String(rest[open.upperBound..<close.lowerBound])
            rest = rest[close.upperBound...]
            if inner.hasPrefix("$") {
                if let tavo = dynamicNames[String(inner.dropFirst())] {
                    result += "{{$\(tavo)}}"
                } else {
                    result += "{{\(inner)}}"
                    report.add("dynamic-value", .lossy, entity, field: field,
                               "{{\(inner)}} has no Tavo equivalent. Tavo won't send the request until it is replaced.",
                               remedy: "Use {{$uuid}}, {{$timestamp}} or {{$isoTimestamp}}, or a variable.")
                }
            } else if Template.isValidName(inner) {
                result += "{{\(inner)}}"
                if inner.hasPrefix("process.env.") {
                    report.add("process-env", .lossy, entity, field: field,
                               "{{\(inner)}} reads Bruno's .env file, which is not imported. Define a variable with this name, or a secret.")
                }
            } else {
                result += "{{\(inner)}}"
                report.add("variable-name", .lossy, entity, field: field,
                           "“\(inner)” is not a valid Tavo variable name, so {{\(inner)}} is sent as written.",
                           remedy: "Rename the variable using letters, digits, “_”, “.” and “-”.")
            }
        }
        return result + rest
    }

    /// Dynamic values of Postman and Bruno with an exact Tavo counterpart.
    static let dynamicNames = ["guid": "uuid", "randomUUID": "uuid", "uuid": "uuid", "timestamp": "timestamp", "isoTimestamp": "isoTimestamp"]

    /// Insomnia's Nunjucks templates. Plain references and the uuid/now tags translate; anything else
    /// (filters, response chaining, prompts) can't run in Tavo and is reported.
    static func nunjucks(_ text: String, report: inout ExportReport, entity: ExportEntity, field: String) -> String {
        guard text.contains("{{") || text.contains("{%") else { return text }
        var result = ""
        var rest = Substring(text)
        while let open = rest.firstRange(of: /\{\{|\{%/) {
            result += Template.literal(String(rest[..<open.lowerBound]))
            let isTag = rest[open] == "{%"
            guard let close = rest[open.upperBound...].range(of: isTag ? "%}" : "}}") else {
                result += Template.literal(String(rest[open.lowerBound...]))
                return result
            }
            let inner = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            let whole = String(rest[open.lowerBound..<close.upperBound])
            rest = rest[close.upperBound...]
            if isTag {
                let words = inner.split(separator: " ").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'\",")) }
                switch (words.first, words.dropFirst().first) {
                case ("raw", _):
                    // Everything up to endraw is literal.
                    if let end = rest.firstRange(of: /\{%-?\s*endraw\s*-?%\}/) {
                        result += Template.literal(String(rest[..<end.lowerBound]))
                        rest = rest[end.upperBound...]
                    }
                case ("uuid", _):
                    result += "{{$uuid}}"
                case ("now", "iso-8601"):
                    result += "{{$isoTimestamp}}"
                case ("now", "unix"):
                    result += "{{$timestamp}}"
                default:
                    result += Template.literal(whole)
                    report.add("template-tag", .lossy, entity, field: field,
                               "The Insomnia template tag “\(words.first ?? "")” can't run in Tavo; it is kept as text.",
                               remedy: "Replace it with a variable or a dynamic value.")
                }
                continue
            }
            var name = inner
            if name.hasPrefix("_.") { name.removeFirst(2) }
            else if let match = name.wholeMatch(of: /_\[\s*['"](.+)['"]\s*\]/) { name = String(match.1) }
            if Template.isValidName(name) {
                result += "{{\(name)}}"
            } else {
                result += Template.literal(whole)
                report.add("template-expression", .lossy, entity, field: field,
                           "The Insomnia expression “\(inner)” can't be evaluated by Tavo; it is kept as text.",
                           remedy: "Replace it with a variable reference.")
            }
        }
        return result + Template.literal(String(rest))
    }

    /// Splits `url` into the part before the query and the raw `name=value` pairs, in order. Values stay
    /// as written (percent escapes included): Tavo keeps valid escapes when it sends a query row.
    static func splitQuery(_ url: String) -> (base: String, query: [KeyValue]) {
        let withoutFragment = url.firstIndex(of: "#").map { String(url[..<$0]) } ?? url
        guard let question = withoutFragment.firstIndex(of: "?") else { return (withoutFragment, []) }
        let rows = withoutFragment[withoutFragment.index(after: question)...].split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return KeyValue(name: String(parts[0]), value: parts.count > 1 ? String(parts[1]) : "")
        }
        return (String(withoutFragment[..<question]), rows)
    }

    /// `application/x-www-form-urlencoded` text for enabled fields. References stay as written, so their
    /// values are inserted unencoded when Tavo sends the body; that is reported.
    static func formBody(_ fields: [KeyValue], report: inout ExportReport, entity: ExportEntity) -> HTTPBody {
        if fields.contains(where: { !$0.enabled }) {
            report.add("form-disabled-field", .lossy, entity, field: "body",
                       "Tavo sends this form as text, which has no disabled fields; disabled fields were left out.")
        }
        let text = fields.filter(\.enabled).map { formEncode($0.name) + "=" + formEncode($0.value) }.joined(separator: "&")
        report.add("form-as-text", .info, entity, field: "body", "The form fields became an encoded text body.")
        if Template.containsSyntax(text) {
            report.add("form-references", .lossy, entity, field: "body",
                       "Variable values inserted into the form text are sent as they are, not form-encoded.")
        }
        return .text(text, contentType: "application/x-www-form-urlencoded")
    }

    private static let formAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._*")

    static func formEncode(_ text: String) -> String {
        Template.parts(of: text).map { part in
            switch part {
            case .text(let literal):
                literal.split(separator: " ", omittingEmptySubsequences: false)
                    .map { $0.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? String($0) }.joined(separator: "+")
                    .replacingOccurrences(of: "{{", with: "%7B%7B")
            case .variable(let name): "{{\(name)}}"
            case .dynamic(let name): "{{$\(name)}}"
            }
        }.joined()
    }

    /// Replaces `:name` path segments with their values, as Postman and Bruno do when they send. A segment
    /// without a value stays as written and is reported.
    static func substitutePathVariables(_ url: String, values: [(String, String)], report: inout ExportReport, entity: ExportEntity) -> String {
        guard !values.isEmpty else { return url }
        let schemeEnd = url.range(of: "://")?.upperBound ?? url.startIndex
        guard let pathStart = url[schemeEnd...].firstIndex(of: "/") else { return url }
        let head = url[..<pathStart]
        let segments = url[pathStart...].split(separator: "/", omittingEmptySubsequences: false).map { segment -> String in
            guard segment.hasPrefix(":"), let value = values.first(where: { $0.0 == segment.dropFirst() })?.1 else { return String(segment) }
            guard !value.isEmpty else {
                report.add("path-variable", .lossy, entity, field: "URL",
                           "The path variable “\(segment)” has no value, so it is sent as written.", remedy: "Replace it with a value or a {{variable}}.")
                return String(segment)
            }
            return value
        }
        report.add("path-variable", .info, entity, field: "URL", "Path variables were written into the URL with their values.")
        return head + segments.joined(separator: "/")
    }

    /// Text from a description that is either a string or `{content: …}`.
    static func description(_ value: ImportValue?) -> String {
        value?.string ?? value?["content"]?.string ?? ""
    }

    /// GraphQL as the JSON body it is sent as.
    static func graphQLBody(query: String, variables: String) -> HTTPBody {
        let trimmed = variables.trimmingCharacters(in: .whitespacesAndNewlines)
        let variablesJSON = trimmed.isEmpty ? "{}" : trimmed
        return .text("{\n  \"query\": \(ExportValue.jsonString(query)),\n  \"variables\": \(variablesJSON)\n}", contentType: "application/json")
    }

    /// Content type for a raw body language (Postman, Bruno).
    static func contentType(forLanguage language: String) -> String {
        switch language.lowercased() {
        case "json": "application/json"
        case "xml": "application/xml"
        case "html": "text/html"
        case "javascript": "application/javascript"
        case "sparql": "application/sparql-query"
        default: "text/plain"
        }
    }
}

extension ExportReport {
    /// Scripts, tests and similar code are never imported or run.
    mutating func scripts(_ entity: ExportEntity, kind: String = "Scripts") {
        add("scripts", .lossy, entity, field: "scripts",
            "\(kind) are not imported and never run: Tavo doesn't run imported code.", remedy: "Recreate the behavior by hand if you need it.")
    }

    mutating func unsupportedBody(_ kind: String, _ entity: ExportEntity) {
        add("body-unsupported", .lossy, entity, field: "body",
            "\(kind) bodies are not supported yet, so the request is imported without a body.", remedy: "Add the body by hand before sending.")
    }
}
