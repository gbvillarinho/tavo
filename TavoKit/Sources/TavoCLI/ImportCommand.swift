import ArgumentParser
import Foundation
import TavoKit

/// `tavo import`: the same detection, mappings, credential handling and publication as the app (ADR 0009).
/// Nothing in the input is run or sent. The CLI has no Keychain access, so recognized credentials become
/// secret variables without values (or stay as text with --credentials plain).
struct Import: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Import a Tavo, Bruno, Postman, Insomnia, OpenAPI, HAR, cURL or variables file as a collection.",
        discussion: """
            The format is detected from the content. Give a file, a collection folder, or - for standard input. \
            --output creates a new collection folder; --into adds the import to an existing collection as one new \
            folder (or request) with its environments, never replacing anything. Differences the import can't \
            represent are refused unless --allow-lossy accepts them. Exit codes: 0 imported (or --check passed), \
            1 destination or write failure, 2 usage error, unsupported input or an unaccepted finding, \
            3 unreadable or malformed input, 130 interrupted before anything was written.
            """
    )

    enum ReportStyle: String, ExpressibleByArgument, CaseIterable { case text, json }
    enum Credentials: String, ExpressibleByArgument, CaseIterable { case secrets, plain }
    enum Variables: String, ExpressibleByArgument, CaseIterable { case keep, replace }

    @Argument(help: ArgumentHelp("The file or folder to import, or - for standard input.", valueName: "path"))
    var input: String

    @Option(help: "Create the collection in this new folder.")
    var output: String?

    @Option(help: "Add the import to this existing collection folder.")
    var into: String?

    @Option(help: "Name for the new collection (default: the imported name).")
    var name: String?

    @Option(help: "With --into: on a collection variable with the same name, keep the existing value or replace it.")
    var variables: Variables = .keep

    @Option(help: "Recognized credentials: secrets (secret variables, no value saved from the CLI) or plain (kept as text in the files).")
    var credentials: Credentials = .secrets

    @Flag(help: "Review the import and report findings without writing anything.")
    var check = false

    @Flag(name: .customLong("allow-lossy"), help: "Accept parts the import can't represent exactly; they are reported.")
    var allowLossy = false

    @Option(help: "How to report findings: text on standard error, or json on standard output.")
    var report: ReportStyle = .text

    func validate() throws {
        if output != nil && into != nil { throw ValidationError("--output and --into are different destinations; use one.") }
        if !check && output == nil && into == nil { throw ValidationError("Give --output or --into, or use --check.") }
        if name != nil && output == nil { throw ValidationError("--name applies to --output.") }
    }

    func run() async throws {
        let task = Task { try await perform() }
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { task.cancel() }
        interrupt.resume()
        do {
            try await task.value
        } catch ImportError.cancelled, is CancellationError {
            fail("Interrupted. Nothing was written.", code: 130)
        }
    }

    private func perform() async throws {
        let options = ImportOptions(credentials: credentials == .plain ? .plainText : .secrets)
        let plan: ImportPlan
        do {
            plan = try Importer.plan(try source(), options: options)
        } catch {
            switch error {
            case .cancelled: throw error
            case .unsupported, .tooLarge, .blocked: fail(error.localizedDescription, code: 2)
            default: fail(error.localizedDescription, code: 3)
            }
        }

        let blockers = plan.findings.filter { $0.severity == .fatal || ($0.severity == .lossy && !allowLossy) }
        if !blockers.isEmpty {
            emitReport(plan, written: nil, conflicts: [], blockers: blockers)
            let hint = blockers.contains { $0.severity == .fatal } ? "" : " --allow-lossy accepts the differences."
            fail("Import refused." + hint, code: 2)
        }
        if check {
            emitReport(plan, written: nil, conflicts: [], blockers: [])
            Foundation.exit(0)
        }

        let (written, conflicts) = try await write(plan, blockers: blockers)
        emitReport(plan, written: written, conflicts: conflicts, blockers: [])
        if report == .text { printError("Imported to \(written)") }
        Foundation.exit(0)
    }

    /// Writes the import; exits with 1 on a destination or write failure (after reporting).
    private func write(_ plan: ImportPlan, blockers: [ImportFinding]) async throws -> (String, [ImportConflict]) {
        do {
            if let into {
                let journal = LocalStorage.journalDirectory(in: LocalStorage.defaultDirectory())
                let store = try await CollectionStore.open(at: URL(fileURLWithPath: into), journalDirectory: journal)
                let prepared = plan.prepare(into: await store.snapshot, parent: nil, variables: variables == .keep ? .keepExisting : .useImported)
                try await store.commitImport(prepared)
                return (store.root.path, prepared.conflicts)
            }
            let prepared = plan.prepareNewCollection(named: name ?? plan.suggestedName)
            return (try CollectionStore.createImported(prepared, at: URL(fileURLWithPath: output ?? "")).path, [])
        } catch ImportError.cancelled {
            throw ImportError.cancelled
        } catch {
            emitReport(plan, written: nil, conflicts: [], blockers: blockers)
            fail(error.localizedDescription, code: 1)
        }
    }

    private func source() throws(ImportError) -> ImportSource {
        guard input == "-" else { return .url(URL(fileURLWithPath: input)) }
        var data = Data()
        while let chunk = try? FileHandle.standardInput.read(upToCount: 1 << 16), !chunk.isEmpty {
            data += chunk
            if data.count > 64 << 20 { throw .tooLarge("Standard input is larger than 64 MB, the most Tavo imports.") }
        }
        guard let text = String(data: data, encoding: .utf8) else { throw .malformed("Standard input is not UTF-8 text.") }
        return .text(text, name: "Imported")
    }

    private func emitReport(_ plan: ImportPlan, written: String?, conflicts: [ImportConflict], blockers: [ImportFinding]) {
        // The CLI can't reach the Keychain: say which secrets need a value.
        let unsaved = plan.secretValues.count
        switch report {
        case .text:
            for finding in plan.findings {
                let label = switch finding.severity {
                case .fatal: "error"
                case .security: "security"
                case .lossy: allowLossy ? "accepted" : "lossy"
                case .info: "note"
                }
                var line = "\(label): \(finding.entity.label)"
                if let field = finding.field { line += ", \(field)" }
                line += ": \(finding.message)"
                if let remedy = finding.remedy, blockers.contains(finding) { line += " \(remedy)" }
                printError(line)
            }
            for conflict in conflicts { printError("conflict: \(conflict.message)") }
            if unsaved > 0 {
                printError("note: \(unsaved) secret value\(unsaved == 1 ? " was" : "s were") not saved: the command line can't write to the Keychain. Set \(unsaved == 1 ? "it" : "them") in Tavo.")
            }
            let s = plan.summary
            printError("\(plan.formatTitle): \(s.requests) request\(s.requests == 1 ? "" : "s"), \(s.folders) folder\(s.folders == 1 ? "" : "s"), "
                       + "\(s.environments) environment\(s.environments == 1 ? "" : "s"), \(s.variables) variable\(s.variables == 1 ? "" : "s") (\(s.secrets) secret).")
        case .json:
            let s = plan.summary
            let document = ImportJSONReport(
                format: plan.format.rawValue, formatTitle: plan.formatTitle, written: written,
                summary: ["folders": s.folders, "requests": s.requests, "environments": s.environments, "variables": s.variables,
                          "secrets": s.secrets, "unsavedSecretValues": unsaved],
                findings: plan.findings.map { finding in
                    .init(code: finding.code, severity: finding.severity.rawValue, blocking: blockers.contains(finding),
                          entity: .init(kind: finding.entity.kind.rawValue, name: finding.entity.name),
                          field: finding.field, message: finding.message, remedy: finding.remedy)
                },
                conflicts: conflicts.map { .init(kind: $0.kind.rawValue, name: $0.name, message: $0.message) }
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            FileHandle.standardOutput.write(((try? encoder.encode(document)) ?? Data()) + Data("\n".utf8))
        }
    }
}

/// The machine-readable report (`--report json`). Never carries secret values.
private struct ImportJSONReport: Encodable {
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
        var name: String
    }

    struct Conflict: Encodable {
        var kind: String
        var name: String
        var message: String
    }

    var format: String
    var formatTitle: String
    var written: String?
    var summary: [String: Int]
    var findings: [Finding]
    var conflicts: [Conflict]
}
