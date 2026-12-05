import ArgumentParser
import Foundation
import TavoKit

@main
struct TavoCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tavo",
        abstract: "Send requests from Tavo collections.",
        discussion: """
            Exit codes: 0 response received (any HTTP status), 1 transport failure or truncated body, \
            2 usage or configuration error, 3 collection could not be read.
            """,
        version: tavoVersion,
        subcommands: [Send.self]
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
        abstract: "Send one saved request and write the response body to standard output."
    )

    @Option(help: "Path to the collection directory.")
    var collection: String

    @Option(help: "The request id (the \"id\" in its .request.json file).")
    var request: String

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

        let execution = await HTTPExecutor().execute(entry.document.http)
        for warning in execution.warnings { printError("warning: \(warning)") }

        switch execution.outcome {
        case .failure(let failure):
            fail("\(failure.title): \(failure.message)", code: 1)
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

private func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

private func fail(_ message: String, code: Int32) -> Never {
    printError("tavo: \(message)")
    exit(code)
}
