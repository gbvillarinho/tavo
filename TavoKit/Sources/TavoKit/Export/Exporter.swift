import Foundation

/// What cURL export writes for variable references.
public enum CurlValues: Hashable, Sendable {
    /// References stay visible as `{{name}}`, for the reader to substitute.
    case template
    /// Shared literal values from the collection and, if given, one environment. Secrets stay
    /// `{{name}}` placeholders; the Keychain, local overrides and globals are never read.
    case sharedValues(environment: UUID?)
}

/// Counts shown before export.
public struct ExportSummary: Sendable, Equatable {
    public var folders: Int
    public var requests: Int
    public var environments: Int
    /// Ancestor folders written only as context for a folder or request export.
    public var contextFolders: Int
    public var files: Int
}

/// A previewed export: the exact output and every finding about it. Building one reads nothing but the
/// captured source and writes nothing; `ExportPublisher` publishes it.
public struct ExportPlan: Sendable {
    public let source: ExportSource
    public let format: ExportFormat
    /// Whether the artifact is the redacted copy (suspected credentials removed).
    public let redacted: Bool
    /// Most severe first.
    public let findings: [ExportFinding]
    public let artifact: ExportArtifact
    public let summary: ExportSummary

    /// Findings that stop this export: fatal ones always, security ones unless the copy is redacted, and
    /// lossy ones unless accepted.
    public func blockers(allowLossy: Bool) -> [ExportFinding] {
        findings.filter { finding in
            switch finding.severity {
            case .fatal: true
            case .security: !redacted
            case .lossy: !allowLossy
            case .info: false
            }
        }
    }

    public var hasSecurityFindings: Bool { findings.contains { $0.severity == .security } }
    public var hasLossyFindings: Bool { findings.contains { $0.severity == .lossy } }
}

/// One concrete switch over formats, shared by the app and the CLI so both produce the same files and findings.
public enum Exporter {
    public static func plan(_ source: ExportSource, format: ExportFormat, redact: Bool = false, curl: CurlValues = .template) throws -> ExportPlan {
        try Task.checkCancellation()
        let original = ExportContent(source)
        let (privacy, redactedContent) = ExportPrivacy.review(original, source: source)
        let content = redact ? redactedContent : original

        let isForeign = [.postman, .bruno, .insomnia].contains(format)
        var report = isForeign ? reviewForeign(source, content, formatName: shortName(format)) : ExportReport(formatName: shortName(format))
        let artifact: ExportArtifact = switch format {
        case .tavo: try NativeExport.write(source, content)
        case .postman: try PostmanExport.write(source, content, report: &report)
        case .bruno: try BrunoExport.write(source, content, report: &report)
        case .insomnia: try InsomniaExport.write(source, content, report: &report)
        case .curl: try curlArtifact(source, content, values: curl, report: &report)
        }

        // Most severe first, then grouped by entity (collection, environments, folders, requests), stable within.
        let kindRank: [ExportEntity.Kind: Int] = [.collection: 0, .environment: 1, .folder: 2, .request: 3]
        let findings = (source.findings + privacy + report.findings).enumerated().sorted { a, b in
            let x = a.element, y = b.element
            if x.severity != y.severity { return x.severity < y.severity }
            if x.entity.kind != y.entity.kind { return kindRank[x.entity.kind]! < kindRank[y.entity.kind]! }
            if x.entity.id != y.entity.id { return x.entity.name.localizedStandardCompare(y.entity.name) == .orderedAscending }
            return a.offset < b.offset
        }.map(\.element)
        let context = source.contextFolders.count
        return ExportPlan(
            source: source, format: format, redacted: redact, findings: findings, artifact: artifact,
            summary: ExportSummary(folders: source.folders.count - context, requests: source.requests.count,
                                   environments: source.environments.count, contextFolders: context, files: artifact.files.count)
        )
    }

    private static func shortName(_ format: ExportFormat) -> String {
        switch format {
        case .tavo: "Tavo"
        case .bruno: "Bruno"
        case .postman: "Postman"
        case .insomnia: "Insomnia"
        case .curl: "cURL"
        }
    }

    /// Request semantics every foreign format is checked for, before its writer adds its own findings.
    private static func reviewForeign(_ source: ExportSource, _ content: ExportContent, formatName: String) -> ExportReport {
        var report = ExportReport(formatName: formatName)
        let defined = Set(content.manifest.variables.map(\.name) + content.environments.flatMap { $0.variables.map(\.name) })
        for request in source.requests {
            guard let document = content.requests[request.id] else { continue }
            ForeignSemantics.reviewRequest(document, definedNames: defined, report: &report)
        }
        return report
    }

    private static func curlArtifact(_ source: ExportSource, _ content: ExportContent, values: CurlValues, report: inout ExportReport) throws -> ExportArtifact {
        guard case .request(let id) = source.scope, let document = content.requests[id] else {
            report.add("curl-scope", .fatal, source.collectionEntity, "cURL exports a single HTTP request.")
            return ExportArtifact(layout: .text, suggestedName: "request.sh", files: [])
        }
        let entity = ExportEntity(kind: .request, id: document.id, name: document.name)
        var http = document.http
        // References still to fill in, read before literal text is unescaped (template) or values substituted.
        var pending = Set(http.templateFields(enabledOnly: true).flatMap { Template.tokens(in: $0) }.map(\.name))
        if values == .template {
            // Write literal text as Tavo sends it: `\{{x}}` is the text `{{x}}`, which the command then shows.
            var literalBraces = false
            func written(_ text: String) -> String {
                Template.parts(of: text).map { part in
                    switch part {
                    case .text(let literal):
                        if literal.contains("{{") { literalBraces = true }
                        return literal
                    case .variable(let name): return "{{\(name)}}"
                    case .dynamic(let name): return "{{$\(name)}}"
                    }
                }.joined()
            }
            http.url = written(http.url)
            for i in http.query.indices { http.query[i].name = written(http.query[i].name); http.query[i].value = written(http.query[i].value) }
            for i in http.headers.indices { http.headers[i].name = written(http.headers[i].name); http.headers[i].value = written(http.headers[i].value) }
            if case .text(let text, let contentType) = http.body { http.body = .text(written(text), contentType: contentType) }
            if literalBraces {
                report.add("literal-braces", .info, entity, field: nil,
                           "Some text contains literal double braces, which look like references in the command but are sent as written.")
            }
        } else if case .sharedValues(let environmentID) = values {
            // Only shared, saved definitions: no Keychain, overrides or globals. One dynamic snapshot.
            let snapshot = CollectionSnapshot(
                root: source.root, manifest: content.manifest, manifestFingerprint: Fingerprint(Data()),
                environments: content.environments.map { EnvironmentEntry(document: $0, relativePath: "", fingerprint: Fingerprint(Data())) }
            )
            let context = VariableContext.assemble(collection: snapshot, environmentID: environmentID, globals: [], dynamic: DynamicValues())
            let resolution = context.resolveWithSecretPlaceholders(http, secrets: { _ in .hidden })
            http = resolution.display
            // What remains: unresolved names and secrets, which the resolver writes back as {{name}}.
            let fields = http.templateFields(enabledOnly: true)
            pending = pending.filter { name in fields.contains { $0.contains("{{\(name)}}") } }
            for problem in resolution.problems {
                report.add("unresolved-variable", .lossy, entity, field: nil, "\(problem.description) It is left as written in the command.")
            }
        }
        let references = pending.sorted()
        if !references.isEmpty {
            report.add("needs-substitution", .info, entity, field: nil,
                       "Replace these references before running the command: " + references.map { "{{\($0)}}" }.joined(separator: ", ") + ".")
        }
        do {
            let command = try http.curlCommand()
            for note in command.notes { report.add("curl-note", .info, entity, note) }
            let name = ExportNaming.fileName(document.name, fallback: "request") + ".sh"
            return ExportArtifact(layout: .text, suggestedName: name, files: [(name, Data((command.text + "\n").utf8))])
        } catch {
            report.add("invalid-request", .fatal, entity, error.message, remedy: "Fix the request so Tavo can send it, then export again.")
            return ExportArtifact(layout: .text, suggestedName: "request.sh", files: [])
        }
    }
}
