import ArgumentParser
import Foundation
import TavoKit

/// `tavo export`: the same selection, privacy review, mappings and publication as the app (ADR 0008).
/// Reads only the collection's shared files: no Keychain, local overrides, globals or network.
struct Export: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Export a collection, folder, request or environments to Tavo, Bruno, Postman, Insomnia or cURL.",
        discussion: """
            Exports the saved files. The whole collection is exported unless --folder, --request or --env selects \
            part of it. Lossy output and suspected credentials are refused unless --allow-lossy or --redact accepts \
            them; neither bypasses a fatal finding. Exit codes: 0 exported (or --check passed), 1 destination or \
            write failure, 2 usage error or an unaccepted finding, 3 unreadable or inconsistent collection, \
            130 interrupted before anything was published.
            """
    )

    enum Format: String, ExpressibleByArgument, CaseIterable {
        case tavo, bruno, postman, insomnia, curl
        var exportFormat: ExportFormat { ExportFormat(rawValue: rawValue)! }
    }

    enum ReportStyle: String, ExpressibleByArgument, CaseIterable { case text, json }

    @Option(help: "Path to the collection directory.")
    var collection: String

    @Option(help: "Export this folder (its id) with its ancestors as context.")
    var folder: String?

    @Option(help: "Export this request (its id) with its ancestors as context.")
    var request: String?

    @Option(name: .customLong("env"), help: ArgumentHelp(
        "Export only this environment, by name or id. Repeatable. With --format curl --resolve-shared: the environment whose values to use.",
        valueName: "name-or-id"))
    var environments: [String] = []

    @Option(name: .customLong("include-env"), help: ArgumentHelp(
        "Environments to include with a collection, folder or request: all, none, or names/ids (repeatable). Default: all for a collection, none otherwise.",
        valueName: "all|none|name-or-id"))
    var includeEnvironments: [String] = []

    @Option(help: "Destination format.")
    var format: Format = .tavo

    @Option(help: "Where to write the export: a new file or folder. Not used with --format curl or --check.")
    var output: String?

    @Flag(help: "Review the export and report findings without writing anything.")
    var check = false

    @Option(help: "How to report findings: text on standard error, or json (on standard output unless it carries the command).")
    var report: ReportStyle = .text

    @Flag(name: .customLong("allow-lossy"), help: "Accept differences the destination can't represent exactly.")
    var allowLossy = false

    @Flag(help: "Export a redacted copy, without values that look like credentials.")
    var redact = false

    @Flag(help: "Replace an existing file at --output (never a folder).")
    var replace = false

    @Flag(name: .customLong("resolve-shared"), help: "cURL: substitute shared literal values from the collection and --env (secrets stay placeholders).")
    var resolveShared = false

    func validate() throws {
        let selectors = [folder != nil, request != nil, !environments.isEmpty && !(format == .curl && request != nil)].filter { $0 }.count
        if selectors > 1 { throw ValidationError("--folder, --request and --env select different things; use one of them.") }
        if format == .curl {
            guard request != nil else { throw ValidationError("--format curl needs --request.") }
            if output != nil { throw ValidationError("--format curl writes the command to standard output; --output isn't used.") }
            if environments.count > 1 { throw ValidationError("--format curl takes at most one --env.") }
            if !environments.isEmpty && !resolveShared { throw ValidationError("--env with --format curl needs --resolve-shared.") }
        } else if resolveShared {
            throw ValidationError("--resolve-shared applies only to --format curl.")
        }
        if !includeEnvironments.isEmpty && !environments.isEmpty && format != .curl {
            throw ValidationError("--include-env applies to collection, folder and request exports, not to --env.")
        }
        if !check && format != .curl && output == nil { throw ValidationError("Give --output, or use --check.") }
        if replace && output == nil { throw ValidationError("--replace needs --output.") }
    }

    func run() async throws {
        // Ctrl-C cancels the export; nothing is published once cancelled before the final rename.
        let task = Task { try await perform() }
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { task.cancel() }
        interrupt.resume()
        do {
            try await task.value
        } catch ExportError.cancelled, is CancellationError {
            fail("Interrupted. Nothing was written.", code: 130)
        }
    }

    private func perform() async throws {
        let url = URL(fileURLWithPath: collection)
        let source: ExportSource
        do {
            let snapshot = try CollectionStore.readSnapshot(at: url).snapshot
            let scope = try scope(in: snapshot)
            let inclusion = try inclusion(in: snapshot)
            source = try ExportSource.capture(collection: url, scope: scope, environments: inclusion,
                                              journalDirectory: LocalStorage.journalDirectory(in: LocalStorage.defaultDirectory()))
        } catch let error as ValidationError {
            fail(error.message, code: 2)
        } catch ExportError.notFound(let reason) {
            fail(reason, code: 2)
        } catch let error as ExportError {
            fail(error.localizedDescription, code: 3)
        } catch {
            fail(error.localizedDescription, code: 3)
        }

        let curlValues: CurlValues = resolveShared ? .sharedValues(environment: source.environments.first?.id) : .template
        let plan = try Exporter.plan(source, format: format.exportFormat, redact: redact, curl: curlValues)
        let blockers = plan.blockers(allowLossy: allowLossy)

        var published: URL?
        func finish(_ code: Int32, message: String? = nil) -> Never {
            emitReport(plan, published: published, blockers: blockers)
            if let message { printError("tavo: \(message)") }
            Foundation.exit(code)
        }

        if !blockers.isEmpty {
            let sourceCodes: Set<String> = ["unsupported-content", "duplicate-id", "unreadable-file", "interrupted-operation"]
            let code: Int32 = blockers.contains { $0.severity == .fatal && sourceCodes.contains($0.code) } ? 3 : 2
            var hints: [String] = []
            if blockers.contains(where: { $0.severity == .security }) { hints.append("--redact exports a redacted copy") }
            if blockers.contains(where: { $0.severity == .lossy }) { hints.append("--allow-lossy accepts the differences") }
            finish(code, message: "Export refused." + (hints.isEmpty ? "" : " " + hints.joined(separator: "; ") + "."))
        }
        if check { finish(0) }

        if let text = plan.artifact.text {
            FileHandle.standardOutput.write(Data(text.utf8))
            finish(0)
        }
        guard let output else { finish(2, message: "Give --output.") }
        let destination = URL(fileURLWithPath: output)
        var reviewed: Fingerprint?
        if replace, case .existingFile(let fingerprint) = ExportPublisher.inspect(destination) { reviewed = fingerprint }
        do {
            published = try ExportPublisher.publish(plan, to: destination, allowLossy: allowLossy, replacing: reviewed)
        } catch ExportError.cancelled {
            throw ExportError.cancelled
        } catch let error as ExportError {
            if case .sourceChanged = error { finish(3, message: error.localizedDescription) }
            finish(1, message: error.localizedDescription)
        }
        if report == .text { printError("Exported to \(published!.path)") }
        finish(0)
    }

    private func scope(in snapshot: CollectionSnapshot) throws -> ExportScope {
        if let folder {
            guard let id = UUID(uuidString: folder) else { throw ValidationError("“\(folder)” is not a folder id.") }
            return .folder(id)
        }
        if let request {
            guard let id = UUID(uuidString: request) else { throw ValidationError("“\(request)” is not a request id.") }
            return .request(id)
        }
        if !environments.isEmpty && format != .curl {
            return .environments(try environments.map { try environmentID($0, in: snapshot.environments) })
        }
        return .collection
    }

    private func inclusion(in snapshot: CollectionSnapshot) throws -> EnvironmentInclusion? {
        if format == .curl {
            // The environment whose shared values --resolve-shared substitutes, and nothing else.
            return .only(try environments.map { try environmentID($0, in: snapshot.environments) })
        }
        guard !includeEnvironments.isEmpty else { return nil }
        if includeEnvironments == ["all"] { return .all }
        if includeEnvironments == ["none"] { return EnvironmentInclusion.none }
        if includeEnvironments.contains("all") || includeEnvironments.contains("none") {
            throw ValidationError("--include-env all and none can't be combined with other values.")
        }
        return .only(try includeEnvironments.map { try environmentID($0, in: snapshot.environments) })
    }

    /// An environment by id, or by a name no other environment has.
    private func environmentID(_ selector: String, in environments: [EnvironmentEntry]) throws -> UUID {
        if let id = UUID(uuidString: selector), environments.contains(where: { $0.id == id }) { return id }
        let matches = environments.filter { $0.document.name == selector }
        let names = environments.map { "“\($0.document.name)”" }.joined(separator: ", ")
        guard let first = matches.first else {
            throw ValidationError("No environment named or with id “\(selector)”. Available: \(names.isEmpty ? "none" : names).")
        }
        guard matches.count == 1 else { throw ValidationError("More than one environment is named “\(selector)”. Use its id instead.") }
        return first.id
    }

    private func emitReport(_ plan: ExportPlan, published: URL?, blockers: [ExportFinding]) {
        switch report {
        case .text:
            for finding in plan.findings {
                let label = switch finding.severity {
                case .fatal: "error"
                case .security: plan.redacted ? "redacted" : "security"
                case .lossy: allowLossy ? "accepted" : "lossy"
                case .info: "note"
                }
                var line = "\(label): \(finding.entity.label)"
                if let field = finding.field { line += ", \(field)" }
                line += ": \(finding.message)"
                if let remedy = finding.remedy, blockers.contains(finding) { line += " \(remedy)" }
                printError(line)
            }
            let s = plan.summary
            printError("\(plan.format.title): \(s.requests) request\(s.requests == 1 ? "" : "s"), \(s.folders) folder\(s.folders == 1 ? "" : "s"), \(s.environments) environment\(s.environments == 1 ? "" : "s")"
                       + (s.contextFolders > 0 ? " (+\(s.contextFolders) ancestor folder\(s.contextFolders == 1 ? "" : "s") as context)" : "") + ".")
        case .json:
            let document = JSONReport(plan: plan, published: published, blockers: blockers)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = ((try? encoder.encode(document)) ?? Data()) + Data("\n".utf8)
            // Standard output carries the cURL command; the report then goes to standard error.
            (plan.artifact.layout == .text && !check ? FileHandle.standardError : FileHandle.standardOutput).write(data)
        }
    }
}

/// The stable machine-readable report (`--report json`).
private struct JSONReport: Encodable {
    struct Finding: Encodable {
        var code: String
        var severity: String
        var blocking: Bool
        var entity: Entity
        var field: String?
        var message: String
        var remedy: String?
    }

    struct Entity: Encodable {
        var kind: String
        var id: String
        var name: String
    }

    var format: String
    var redacted: Bool
    var published: String?
    var summary: [String: Int]
    var findings: [Finding]

    init(plan: ExportPlan, published: URL?, blockers: [ExportFinding]) {
        format = plan.format.rawValue
        redacted = plan.redacted
        self.published = published?.path
        summary = ["folders": plan.summary.folders, "requests": plan.summary.requests, "environments": plan.summary.environments,
                   "contextFolders": plan.summary.contextFolders, "files": plan.summary.files]
        findings = plan.findings.map { finding in
            Finding(code: finding.code, severity: finding.severity.rawValue, blocking: blockers.contains(finding),
                    entity: Entity(kind: finding.entity.kind.rawValue, id: finding.entity.id.uuidString, name: finding.entity.name),
                    field: finding.field, message: finding.message, remedy: finding.remedy)
        }
    }
}
