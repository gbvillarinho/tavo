import Foundation

/// The saved documents an export writes. Starts as the captured documents; the privacy review may
/// produce a redacted copy. Writers read documents from here and the hierarchy from `ExportSource`.
struct ExportContent: Sendable {
    var manifest: CollectionManifest
    var folders: [UUID: FolderManifest]
    var requests: [UUID: RequestDocument]
    var environments: [EnvironmentDocument]

    init(_ source: ExportSource) {
        manifest = source.manifest
        folders = Dictionary(source.folders.map { ($0.id, $0.manifest) }, uniquingKeysWith: { first, _ in first })
        requests = Dictionary(source.requests.map { ($0.id, $0.document) }, uniquingKeysWith: { first, _ in first })
        environments = source.environments.map(\.document)
    }
}

/// Recognizable credential syntax, independent of the field's name. A signal, not a guarantee: text
/// saved without provenance can't be proven free of credentials.
enum CredentialPatterns {
    private static let expressions: [NSRegularExpression] = [
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
        #"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
        #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#,
        #"\bgh[pousr]_[A-Za-z0-9]{36,}\b"#,
        #"\bgithub_pat_[A-Za-z0-9_]{22,}"#,
        #"\bxox[abprs]-[A-Za-z0-9-]{10,}"#,
        #"\b[sr]k_(?:live|test)_[A-Za-z0-9]{16,}"#,
        #"\bAIza[0-9A-Za-z_-]{35}"#,
        #"\bsk-[A-Za-z0-9_-]{20,}"#,
        #"\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{16,}"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    static func matches(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..., in: text)
        return expressions.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    private static let machinePath = try! NSRegularExpression(pattern: #"(?:/Users/|/home/)[^/\s"'{}]+/|[A-Za-z]:\\Users\\"#)

    /// A path that names this Mac's user, such as `/Users/name/…`.
    static func containsMachinePath(_ text: String) -> Bool {
        machinePath.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

/// The export privacy boundary. Unlike the save-time check, which accepts short words around references
/// and ignores values already in the file, export inspects every selected document, disabled rows
/// included, and accepts only an exact reference or a documented auth scheme followed by one reference.
enum ExportPrivacy {
    /// HTTP authentication schemes (IANA registry plus common token schemes) that may precede a reference.
    static let authSchemes: Set<String> = [
        "basic", "bearer", "digest", "dpop", "hoba", "mutual", "negotiate", "ntlm", "oauth", "scram-sha-1", "scram-sha-256",
        "vapid", "token", "bot", "apikey",
    ]

    /// A value that names its credential instead of containing it: `{{token}}` or `Bearer {{token}}`.
    static func isReferenceOnly(_ value: String) -> Bool {
        let parts = Template.parts(of: value)
        func isReference(_ part: Template.Part) -> Bool {
            if case .text = part { return false }
            return true
        }
        if parts.count == 1 { return isReference(parts[0]) }
        guard parts.count == 2, case .text(let scheme) = parts[0], isReference(parts[1]), scheme.hasSuffix(" ") else { return false }
        return authSchemes.contains(scheme.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// Why a value in a field named `name` must not be shared as is, or `nil`.
    static func classify(name: String, value: String) -> (code: String, reason: String)? {
        guard !value.isEmpty else { return nil }
        if CredentialPatterns.matches(value) {
            return ("credential-detected", "It contains text that looks like a credential.")
        }
        if HTTPRequest.isSensitiveName(name) && !isReferenceOnly(value) {
            return ("credential-suspected", "Its name suggests a credential and its value is not just a variable reference.")
        }
        if CredentialPatterns.containsMachinePath(value) {
            return ("machine-path", "It contains a path that names a user on this Mac.")
        }
        return nil
    }

    /// Reviews every document and returns the findings plus the copy an Export Redacted Copy would write.
    static func review(_ content: ExportContent, source: ExportSource) -> (findings: [ExportFinding], redacted: ExportContent) {
        var findings: [ExportFinding] = []
        var redacted = content
        let remedy = "Export a redacted copy, or replace the value with a variable reference (a secret for credentials) and save."

        func note(_ code: String, _ entity: ExportEntity, _ field: String, _ message: String) {
            findings.append(ExportFinding(code: code, severity: .security, entity: entity, field: field, message: message, remedy: remedy))
        }

        // Names: a label that looks like a credential is replaced by a neutral one.
        func reviewName(_ name: String, kind: ExportEntity.Kind, id: UUID) -> String? {
            guard CredentialPatterns.matches(name) else { return nil }
            note("credential-in-name", ExportEntity(kind: kind, id: id, name: name), "name",
                 "The name looks like it contains a credential. The redacted copy is named by its id.")
            return "\(kind.rawValue.capitalized) \(id.uuidString.prefix(8))"
        }

        func reviewBindings(_ bindings: inout [VariableBinding], entity: ExportEntity, scope: String) {
            for index in bindings.indices {
                let binding = bindings[index]
                if let value = binding.literal, let (code, reason) = classify(name: binding.name, value: value) {
                    note(code, entity, "\(scope) variable “\(binding.name)”", "\(reason) The redacted copy keeps the variable with an empty value.")
                    bindings[index].value = .literal("")
                }
                if CredentialPatterns.matches(binding.description) || CredentialPatterns.containsMachinePath(binding.description) {
                    note("credential-detected", entity, "description of \(scope) variable “\(binding.name)”",
                         "The description contains text that looks like a credential or a private path. The redacted copy leaves it empty.")
                    bindings[index].description = ""
                }
            }
        }

        // Descriptions are free text: only recognizable credentials and private paths are flagged.
        func reviewDescription(_ text: String, entity: ExportEntity) -> Bool {
            guard CredentialPatterns.matches(text) || CredentialPatterns.containsMachinePath(text) else { return false }
            note("credential-detected", entity, "description",
                 "The description contains text that looks like a credential or a private path. The redacted copy leaves it empty.")
            return true
        }

        let collection = source.collectionEntity
        if source.scope.includesCollectionContent {
            if let name = reviewName(content.manifest.name, kind: .collection, id: content.manifest.id) { redacted.manifest.name = name }
            if reviewDescription(content.manifest.description, entity: collection) { redacted.manifest.description = "" }
            reviewBindings(&redacted.manifest.variables, entity: collection, scope: "collection")
            for (id, folder) in content.folders.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                if let name = reviewName(folder.name, kind: .folder, id: id) { redacted.folders[id]?.name = name }
                if reviewDescription(folder.description, entity: ExportEntity(kind: .folder, id: id, name: folder.name)) { redacted.folders[id]?.description = "" }
            }
        }
        for index in redacted.environments.indices {
            let environment = content.environments[index]
            let entity = ExportEntity(kind: .environment, id: environment.id, name: environment.name)
            if let name = reviewName(environment.name, kind: .environment, id: environment.id) { redacted.environments[index].name = name }
            reviewBindings(&redacted.environments[index].variables, entity: entity, scope: "environment")
        }
        for request in source.requests {
            guard var document = content.requests[request.id] else { continue }
            let entity = ExportEntity(kind: .request, id: document.id, name: document.name)
            if let name = reviewName(document.name, kind: .request, id: document.id) { document.name = name }
            if reviewDescription(document.description, entity: entity) { document.description = "" }
            document.http = reviewRequest(document.http, entity: entity, note: note)
            redacted.requests[request.id] = document
        }
        return (findings, redacted)
    }

    private static func reviewRequest(_ http: HTTPRequest, entity: ExportEntity, note: (String, ExportEntity, String, String) -> Void) -> HTTPRequest {
        var http = http
        let keep = "The redacted copy keeps the row with an empty value."
        for index in http.headers.indices {
            let row = http.headers[index]
            if let (code, reason) = classify(name: row.name, value: row.value) {
                note(code, entity, "header \(index + 1) “\(row.name)”", "\(reason) \(keep)")
                http.headers[index].value = ""
            }
        }
        for index in http.query.indices {
            let row = http.query[index]
            if let (code, reason) = classify(name: row.name, value: row.value) {
                note(code, entity, "query parameter \(index + 1) “\(row.name)”", "\(reason) \(keep)")
                http.query[index].value = ""
            }
        }
        http.url = reviewURL(http.url, entity: entity, note: note)

        if case .text(let text, let contentType) = http.body, !text.isEmpty {
            let fields = bodyCredentialFields(text, contentType: contentType)
            for field in fields {
                note(field.code, entity, field.label, "\(field.reason) Tavo can't remove it without rewriting the body, so the redacted copy leaves the whole body empty.")
            }
            if !fields.isEmpty { http.body = .text("", contentType: contentType) }
        }
        return http
    }

    /// User information and credential-like query pairs written into the URL itself.
    private static func reviewURL(_ url: String, entity: ExportEntity, note: (String, ExportEntity, String, String) -> Void) -> String {
        var url = url
        if let schemeEnd = url.range(of: "://") {
            let authorityEnd = url[schemeEnd.upperBound...].firstIndex { "/?#".contains($0) } ?? url.endIndex
            if let at = url[schemeEnd.upperBound..<authorityEnd].lastIndex(of: "@") {
                note("credential-in-url", entity, "URL user information",
                     "The URL contains a user name or password. The redacted copy removes them from the URL.")
                url.removeSubrange(schemeEnd.upperBound...at)
            }
        }
        guard let question = url.firstIndex(of: "?") else { return redactPatterns(url, entity: entity, note: note) }
        let fragmentStart = url[question...].firstIndex(of: "#") ?? url.endIndex
        var pairs = url[url.index(after: question)..<fragmentStart].split(separator: "&", omittingEmptySubsequences: false).map(String.init)
        for index in pairs.indices {
            let pair = pairs[index]
            let equals = pair.firstIndex(of: "=")
            let name = String(pair[..<(equals ?? pair.endIndex)])
            let value = equals.map { String(pair[pair.index(after: $0)...]) } ?? ""
            let decodedName = name.removingPercentEncoding ?? name
            if let (code, reason) = classify(name: decodedName, value: value.removingPercentEncoding ?? value) {
                note(code, entity, "URL query “\(decodedName)”", "\(reason) The redacted copy keeps the parameter with an empty value.")
                pairs[index] = name + "="
            }
        }
        let base = redactPatterns(String(url[..<question]), entity: entity, note: note)
        return base + "?" + pairs.joined(separator: "&") + url[fragmentStart...]
    }

    /// Credential-shaped text or a private path before the query: the redacted copy leaves that part empty,
    /// since no surgical edit can be shown to keep the rest of the URL meaningful.
    private static func redactPatterns(_ text: String, entity: ExportEntity, note: (String, ExportEntity, String, String) -> Void) -> String {
        guard CredentialPatterns.matches(text) || CredentialPatterns.containsMachinePath(text) else { return text }
        note("credential-detected", entity, "URL", "The URL contains text that looks like a credential. The redacted copy leaves the URL empty.")
        return ""
    }

    struct BodyField { var code: String; var label: String; var reason: String }

    /// Credential-like fields in a text body, found without parsing or reserializing it, so a body
    /// without findings is written byte for byte.
    static func bodyCredentialFields(_ text: String, contentType: String) -> [BodyField] {
        var fields: [BodyField] = []
        var seen = Set<String>()
        func add(_ code: String, _ label: String, _ reason: String) {
            if seen.insert(label).inserted { fields.append(BodyField(code: code, label: label, reason: reason)) }
        }
        if CredentialPatterns.matches(text) { add("credential-detected", "body", "The body contains text that looks like a credential.") }
        if CredentialPatterns.containsMachinePath(text) { add("machine-path", "body", "The body contains a path that names a user on this Mac.") }

        let range = NSRange(text.startIndex..., in: text)
        func capture(_ match: NSTextCheckingResult, _ group: Int) -> String {
            Range(match.range(at: group), in: text).map { String(text[$0]) } ?? ""
        }
        // JSON-like members, including JSON that is only valid after substitution ("n": {{count}}).
        for match in jsonMember.matches(in: text, range: range) {
            let key = capture(match, 1)
            let value = match.range(at: 2).location != NSNotFound ? unescapeJSON(capture(match, 2)) : capture(match, 3)
            if HTTPRequest.isSensitiveName(key), !value.isEmpty, !isReferenceOnly(value) {
                add("credential-suspected", "body field “\(key)”", "The body has a field whose name suggests a credential.")
            }
        }
        // XML-like elements: <password>…</password>.
        for match in xmlElement.matches(in: text, range: range) where HTTPRequest.isSensitiveName(capture(match, 1)) {
            let value = capture(match, 2)
            if !value.isEmpty, !isReferenceOnly(value) {
                add("credential-suspected", "body element “\(capture(match, 1))”", "The body has an element whose name suggests a credential.")
            }
        }
        // Form-encoded text: name=value&name=value.
        let isForm = contentType.lowercased().contains("x-www-form-urlencoded")
            || (!text.contains(where: \.isWhitespace) && text.contains("=") && !text.hasPrefix("{") && !text.hasPrefix("<"))
        if isForm {
            for pair in text.split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let name = String(parts[0]).removingPercentEncoding ?? String(parts[0])
                let value = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : ""
                if HTTPRequest.isSensitiveName(name), !value.isEmpty, !isReferenceOnly(value) {
                    add("credential-suspected", "body field “\(name)”", "The body has a form field whose name suggests a credential.")
                }
            }
        }
        return fields
    }

    private static let jsonMember = try! NSRegularExpression(pattern: #""((?:[^"\\]|\\.){1,200})"\s*:\s*(?:"((?:[^"\\]|\\.)*)"|([^\s,}\]"{\[][^,}\]\n]*))"#)
    private static let xmlElement = try! NSRegularExpression(pattern: #"<([A-Za-z_][\w.-]{0,100})(?:\s[^>]*)?>([^<]+)</\1>"#)

    private static func unescapeJSON(_ text: String) -> String {
        (try? JSONSerialization.jsonObject(with: Data("\"\(text)\"".utf8), options: .fragmentsAllowed) as? String) ?? text
    }
}
