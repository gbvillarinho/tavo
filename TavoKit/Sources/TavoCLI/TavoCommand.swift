import ArgumentParser
import Foundation
import TavoKit

@main
struct TavoCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tavo",
        abstract: "Send and export requests from Tavo collections.",
        discussion: """
            Run `tavo help send` or `tavo help export` for each command's exit codes.
            """,
        version: tavoVersion,
        subcommands: [Send.self, Export.self, Import.self]
    )

    /// Same as the default entry point, except usage errors exit with 2 (ArgumentParser uses 64).
    static func main() async {
        do {
            var command = try parseAsRoot()
            if var command = command as? any AsyncParsableCommand {
                try await command.run()
            } else {
                try command.run()
            }
        } catch {
            if exitCode(for: error) == .validationFailure {
                printError(fullMessage(for: error))
                Foundation.exit(2)
            }
            exit(withError: error)
        }
    }
}

struct Send: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Send one saved request and write the response body to standard output.",
        discussion: """
            Exit codes: 0 response received (any HTTP status), 1 transport failure or truncated body, \
            2 usage or configuration error, 3 collection could not be read.
            """
    )

    @Option(help: "Path to the collection directory.")
    var collection: String

    @Option(help: "The request id (the \"id\" in its .request.json file).")
    var request: String

    @Option(name: .customLong("env"), help: "The environment to use, by name or id. Without it, no environment is used.")
    var environment: String?

    @Option(name: .customLong("var"), help: ArgumentHelp("A temporary variable, NAME=VALUE; overrides every other scope. Repeatable.", valueName: "name=value"))
    var variables: [String] = []

    @Option(name: .customLong("secret-from-env"), help: ArgumentHelp(
        "A temporary secret variable whose value is read from an environment variable of this process: NAME=ENV_VAR. It is never printed. Repeatable.",
        valueName: "name=env_var"))
    var secrets: [String] = []

    func run() async throws {
        guard let requestID = UUID(uuidString: request) else {
            throw ValidationError("“\(request)” is not a request id.")
        }
        let store: CollectionStore
        do {
            store = try await CollectionStore.open(at: URL(fileURLWithPath: collection))
        } catch {
            fail(error.localizedDescription, code: 3)
        }
        let snapshot = await store.snapshot
        guard let entry = snapshot.request(requestID) else {
            let skipped = snapshot.issues.map { "\n  \($0.path): \($0.message)" }.joined()
            fail("No request with id \(requestID) in \(snapshot.root.path).\(skipped)", code: 2)
        }
        guard entry.canSend else {
            fail("\(entry.relativePath) can't be sent: \(entry.restriction?.description ?? "")", code: 3)
        }

        // Same resolver and secret lookup as the app. Keychain values exist only for collections the app
        // has opened on this Mac (they are keyed by its local identity).
        let local = try? LocalStorage.read(LocalState.self, named: LocalStorage.stateFileName, in: LocalStorage.defaultDirectory())
        let localCollection = local?.collection(atPath: snapshot.root.path)
        let context = try variableContext(for: snapshot, local: local)
        let keychain = SecretStore.keychain()
        let resolution = context.resolve(entry.document.http) { ref in
            switch ref.owner {
            case .global: return keychain.lookup(SecretStore.account(globalBinding: ref.binding))
            case .collection:
                guard let localCollection else { return .missing }
                return keychain.lookup(SecretStore.account(collection: localCollection.id, binding: ref.binding))
            }
        }
        guard resolution.canSend else {
            let hint = resolution.problems.contains { if case .secretMissing = $0 { true } else { false } }
                ? "\nPass secrets with --secret-from-env NAME=ENV_VAR." : ""
            fail("The request can't be sent:\n" + resolution.problems.map { "  \($0)" }.joined(separator: "\n") + hint, code: 2)
        }
        let execution = await HTTPExecutor().execute(resolution.request)
        for warning in resolution.warnings + execution.warnings { printError("warning: \(resolution.redact(warning))") }

        switch execution.outcome {
        case .failure(let failure):
            fail(resolution.redact("\(failure.title): \(failure.message)"), code: 1)
        case .response(let response):
            let size = ByteCountFormatter.string(fromByteCount: Int64(response.body.count), countStyle: .file)
            let protocolName = execution.metrics?.protocolName.map { " · \($0)" } ?? ""
            let status = "\(response.statusCode) \(response.standardReason)".trimmingCharacters(in: .whitespaces)
            printError("\(status) · \(execution.duration.formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow))) · \(size)\(protocolName)")
            FileHandle.standardOutput.write(response.body)
            if let truncation = response.truncation {
                fail("The body exceeded \(truncation.limit) bytes; only the beginning was written.", code: 1)
            }
        }
    }
}

extension Send {
    /// Temporary variables from `--var` and `--secret-from-env`, the selected environment, the
    /// collection and this Mac's global variables and overrides, in that order of precedence.
    func variableContext(for snapshot: CollectionSnapshot, local: LocalState?) throws -> VariableContext {
        var temporary: [VariableDefinition] = []
        for argument in variables {
            let (name, value) = try pair(argument, option: "--var")
            temporary.append(VariableDefinition(name: name, value: .text(value), source: .temporary))
        }
        for argument in secrets {
            let (name, variable) = try pair(argument, option: "--secret-from-env")
            guard let value = ProcessInfo.processInfo.environment[variable] else {
                throw ValidationError("--secret-from-env: the environment variable \(variable) is not set.")
            }
            temporary.append(VariableDefinition(name: name, value: .secretText(value), source: .temporary))
        }

        var environmentID: UUID?
        if let environment {
            let matches = snapshot.environments.filter { $0.id.uuidString.caseInsensitiveCompare(environment) == .orderedSame }
                + snapshot.environments.filter { $0.document.name == environment }
            let names = snapshot.environments.map { "“\($0.document.name)”" }.joined(separator: ", ")
            guard let first = matches.first else {
                throw ValidationError("No environment named or with id “\(environment)”. Available: \(names.isEmpty ? "none" : names).")
            }
            guard matches.count == 1 else {
                throw ValidationError("More than one environment is named “\(environment)”. Use its id instead.")
            }
            environmentID = first.id
        }

        return VariableContext.assemble(
            collection: snapshot, environmentID: environmentID,
            overrides: local?.collection(atPath: snapshot.root.path)?.overrideValues ?? [:],
            globals: local?.globals ?? [], temporary: temporary, dynamic: DynamicValues()
        )
    }

    private func pair(_ argument: String, option: String) throws -> (String, String) {
        guard let equals = argument.firstIndex(of: "="), Template.isValidName(String(argument[..<equals])) else {
            throw ValidationError("\(option) expects NAME=VALUE with a valid variable name, got “\(argument)”.")
        }
        return (String(argument[..<equals]), String(argument[argument.index(after: equals)...]))
    }
}

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func fail(_ message: String, code: Int32) -> Never {
    printError("tavo: \(message)")
    exit(code)
}
