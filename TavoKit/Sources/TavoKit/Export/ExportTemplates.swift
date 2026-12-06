import Foundation

/// How a destination writes Tavo's template parts. Text is parsed with Tavo's grammar first; only
/// references and the three dynamic values are translated, and literal text is escaped or reported, never
/// turned into an active expression of the destination.
struct TemplateDialect: Sendable {
    enum Literal: Sendable {
        /// The literal reads the same in the destination.
        case inert(String)
        /// Written as is, but the destination may treat part of it as a reference.
        case ambiguous(String)
        /// No inert form exists.
        case impossible
    }

    var formatName: String
    /// The destination text for `{{name}}`, and whether every Tavo name maps exactly.
    var reference: @Sendable (String) -> (text: String, exact: Bool)
    /// Destination text for Tavo's dynamic values, by name without `$`.
    var dynamic: [String: String]
    var literal: @Sendable (String) -> Literal

    /// `{{name}}` with Postman's and Bruno's dynamic names; literal `{{` can't be escaped there.
    static func doubleBrace(_ formatName: String) -> TemplateDialect {
        TemplateDialect(
            formatName: formatName,
            reference: { ("{{\($0)}}", true) },
            dynamic: ["uuid": "{{$guid}}", "timestamp": "{{$timestamp}}", "isoTimestamp": "{{$isoTimestamp}}"],
            literal: { $0.contains("{{") ? .ambiguous($0) : .inert($0) }
        )
    }

    /// Insomnia renders every field with Nunjucks: names go through `_`, and literal text that holds
    /// template delimiters is wrapped in a raw block.
    static let insomnia = TemplateDialect(
        formatName: "Insomnia",
        reference: { name in
            let simple = name.unicodeScalars.allSatisfy { $0 == "_" || ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) }
            return simple ? ("{{ _.\(name) }}", true) : ("{{ _['\(name)'] }}", false)
        },
        dynamic: ["uuid": "{% uuid 'v4' %}", "timestamp": "{% now 'unix' %}", "isoTimestamp": "{% now 'iso-8601' %}"],
        literal: { text in
            guard ["{{", "{%", "{#"].contains(where: text.contains) else { return .inert(text) }
            if text.range(of: #"\{%-?\s*endraw"#, options: .regularExpression) != nil { return .impossible }
            return .inert("{% raw %}\(text){% endraw %}")
        }
    )
}

/// Collects the findings of one export and writes translated text.
struct ExportReport {
    var formatName: String
    private(set) var findings: [ExportFinding] = []
    private var seen = Set<String>()

    init(formatName: String) { self.formatName = formatName }

    /// Records a finding once per code, entity and field.
    mutating func add(_ code: String, _ severity: ExportFinding.Severity, _ entity: ExportEntity, field: String? = nil, _ message: String, remedy: String? = nil) {
        guard seen.insert("\(code)|\(entity.id)|\(field ?? "")").inserted else { return }
        findings.append(ExportFinding(code: code, severity: severity, entity: entity, field: field, message: message, remedy: remedy))
    }

    /// `text` in the destination's syntax. `literal` transforms literal text first (query encoding), so
    /// references are never encoded and escaped braces stay literal.
    mutating func translate(
        _ text: String, dialect: TemplateDialect, entity: ExportEntity, field: String, literal transform: ((String) -> String)? = nil
    ) -> String {
        guard transform != nil || Template.containsSyntax(text) || dialect.literal(text).isChanged(from: text) else { return text }
        var result = ""
        for part in Template.parts(of: text) {
            switch part {
            case .text(let raw):
                let literal = transform?(raw) ?? raw
                switch dialect.literal(literal) {
                case .inert(let written):
                    result += written
                case .ambiguous(let written):
                    result += written
                    add("literal-template-syntax", .lossy, entity, field: field,
                        "Literal “{{” text may be read as a variable reference by \(formatName).",
                        remedy: "Avoid literal double braces in exported requests.")
                case .impossible:
                    add("literal-template-syntax", .fatal, entity, field: field,
                        "The text contains template syntax that can't be kept literal in \(formatName).",
                        remedy: "Remove the template delimiters from this field, or export to another format.")
                    result += literal
                }
            case .variable(let name):
                let (written, exact) = dialect.reference(name)
                result += written
                if !exact {
                    add("variable-name", .lossy, entity, field: field,
                        "The variable name “\(name)” uses characters \(formatName) reads differently; it is written in a form that may not resolve the same way.")
                }
            case .dynamic(let name):
                if let written = dialect.dynamic[name] {
                    result += written
                    add("dynamic-value", .lossy, entity, field: field,
                        "{{$\(name)}} becomes \(formatName)'s equivalent, which may produce a new value at each occurrence; Tavo uses one value per send.")
                } else {
                    result += "{{$\(name)}}"
                    add("dynamic-value", .lossy, entity, field: field, "{{$\(name)}} has no equivalent in \(formatName) and is written as is.")
                }
            }
        }
        return result
    }
}

private extension TemplateDialect.Literal {
    func isChanged(from text: String) -> Bool {
        if case .inert(let written) = self { return written != text }
        return true
    }
}

/// Behavior a foreign destination can't be shown to reproduce, reported once per entity (ADR 0008).
/// Native export preserves all of it and skips this analysis.
enum ForeignSemantics {
    static let standardMethods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    static func reviewRequest(_ document: RequestDocument, definedNames: Set<String>, report: inout ExportReport) {
        let http = document.http
        let entity = ExportEntity(kind: .request, id: document.id, name: document.name)
        let format = report.formatName

        if !standardMethods.contains(http.method) {
            report.add("method-spelling", .lossy, entity, field: "method",
                       "The method “\(http.method)” is not a standard upper-case method; \(format) may change its spelling.")
        }
        if http.url.contains("?") {
            report.add("embedded-query", .lossy, entity, field: "URL",
                       "The URL has its own query string. Tavo sends it before the query rows; \(format) may encode or order it differently.")
        }
        let enabledRows = http.query.filter { $0.enabled && !($0.name.isEmpty && $0.value.isEmpty) }
        if enabledRows.contains(where: { needsQueryEncoding($0.name, isName: true) || needsQueryEncoding($0.value, isName: false) }) {
            report.add("query-encoding", .lossy, entity, field: "query",
                       "Query values contain characters Tavo percent-encodes when sending; \(format) may encode them differently.")
        }
        if hasPathReference(http.url) {
            report.add("path-interpolation", .lossy, entity, field: "URL",
                       "Tavo percent-encodes variable values inserted into the URL path; \(format) inserts them as written.")
        }
        var headerCounts: [String: Int] = [:]
        for header in http.headers where header.enabled && !header.name.isEmpty { headerCounts[header.name.lowercased(), default: 0] += 1 }
        if headerCounts.values.contains(where: { $0 > 1 }) {
            report.add("repeated-header", .lossy, entity, field: "headers",
                       "A header is repeated. Tavo sends one combined line; \(format) may send separate lines.")
        }
        if case .text(let text, let contentType) = http.body {
            let header = http.headers.first { $0.enabled && $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
            if let header, !contentType.isEmpty, header.caseInsensitiveCompare(contentType) != .orderedSame {
                report.add("content-type-conflict", .lossy, entity, field: "body",
                           "The Content-Type header differs from the body type. Tavo sends the header; \(format) may send either.")
            }
            if text.isEmpty, !contentType.isEmpty {
                report.add("empty-body", .lossy, entity, field: "body",
                           "The body is empty. Tavo then sends no body and no Content-Type; \(format) may send the content type.")
            }
            if !text.isEmpty, ["GET", "HEAD"].contains(http.method.uppercased()) {
                report.add("body-not-sent", .lossy, entity, field: "body",
                           "Tavo can't send a body with \(http.method.uppercased()); \(format) may send it.")
            }
            if (header ?? contentType).lowercased().contains("json"), Template.tokens(in: text).contains(where: { !$0.isDynamic }) {
                report.add("json-interpolation", .lossy, entity, field: "body",
                           "Tavo escapes values inserted into JSON strings; \(format) inserts them as written.")
            }
        }
        let referenced = Set(http.templateFields(enabledOnly: false).flatMap { Template.tokens(in: $0) }.filter { !$0.isDynamic }.map(\.name))
        for name in referenced.subtracting(definedNames).sorted() {
            report.add("undefined-variable", .lossy, entity, field: "{{\(name)}}",
                       "“\(name)” is not defined in the exported collection or environments (it may be a global variable). Tavo blocks sending until it is set; \(format) sends the text as written.",
                       remedy: "Define it as a collection variable, or set it in \(format) after import.")
        }
    }

    /// Variables written in one scope, with the bindings the destination can't hold reported and left out.
    /// Within a Tavo scope the first enabled binding of a name wins; later enabled ones never apply.
    static func bindings(
        _ bindings: [VariableBinding], entity: ExportEntity, scope: String, keepsDisabled: Bool, keepsDescriptions: Bool, report: inout ExportReport
    ) -> [VariableBinding] {
        var winners = Set<String>()
        var result: [VariableBinding] = []
        let format = report.formatName
        for binding in bindings {
            let field = "\(scope) variable “\(binding.name)”"
            if !binding.enabled && !keepsDisabled {
                report.add("disabled-variable", .lossy, entity, field: field, "\(format) can't keep a disabled variable; it is left out.")
                continue
            }
            if binding.enabled {
                guard winners.insert(binding.name).inserted else {
                    report.add("duplicate-variable", .lossy, entity, field: field,
                               "Another enabled “\(binding.name)” comes first in this scope, so this one never applies in Tavo; it is left out.")
                    continue
                }
            }
            if binding.isSecret {
                report.add("secret-unset", .lossy, entity, field: field,
                           "Secrets are never exported. The variable is written without a value: \(format) sends an empty value where Tavo would block until it is set.",
                           remedy: "Set the credential in \(format) after import.")
            }
            if Template.containsSyntax(binding.literal ?? "") {
                report.add("nested-reference", .lossy, entity, field: field,
                           "The value refers to other variables; \(format) may resolve nested, missing or circular references differently.")
            }
            if !binding.description.isEmpty && !keepsDescriptions {
                report.add("description-dropped", .lossy, entity, field: field, "\(format) has no place for the description; it is left out.")
            }
            result.append(binding)
        }
        return result
    }

    static func environment(_ environment: EnvironmentDocument, report: inout ExportReport) {
        if environment.confirmBeforeSending {
            report.add("confirm-before-sending", .lossy, ExportEntity(kind: .environment, id: environment.id, name: environment.name),
                       field: "confirm before sending", "\(report.formatName) won't ask before sending with this environment.")
        }
    }

    /// Whether a reference sits in the URL path: after the first `/` that follows the scheme and host
    /// (which may themselves come from a leading variable, as in `{{base}}/users/{{id}}`).
    static func hasPathReference(_ url: String) -> Bool {
        let afterScheme = url.range(of: "://")?.upperBound ?? url.startIndex
        guard let pathStart = url[afterScheme...].firstIndex(of: "/") else { return false }
        return Template.tokens(in: url).contains { !$0.isDynamic && $0.range.lowerBound > pathStart }
    }

    static func needsQueryEncoding(_ text: String, isName: Bool) -> Bool {
        Template.parts(of: text).contains { part in
            guard case .text(let literal) = part else { return false }
            return HTTPRequest.encodeQueryComponent(literal, isName: isName) != literal
        }
    }

    /// `base` with already written query `items` appended before any fragment.
    static func appendQuery(_ items: [String], to base: String) -> String {
        guard !items.isEmpty else { return base }
        let fragment = base.firstIndex(of: "#") ?? base.endIndex
        let head = String(base[..<fragment])
        let separator = head.contains("?") ? (head.hasSuffix("?") || head.hasSuffix("&") ? "" : "&") : "?"
        return head + separator + items.joined(separator: "&") + base[fragment...]
    }

    /// Enabled query rows that Tavo sends (a row with neither name nor value is skipped).
    static func sentQueryRows(_ http: HTTPRequest) -> [KeyValue] {
        http.query.filter { $0.enabled && !($0.name.isEmpty && $0.value.isEmpty) }
    }
}

extension HTTPRequest {
    /// Every text field that can hold references: URL, query and header names and values, and the body.
    func templateFields(enabledOnly: Bool) -> [String] {
        var fields = [url]
        for row in query where row.enabled || !enabledOnly { fields += [row.name, row.value] }
        for row in headers where row.enabled || !enabledOnly { fields += [row.name, row.value] }
        if case .text(let text, _) = body { fields.append(text) }
        return fields
    }
}
