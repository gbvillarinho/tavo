import Foundation
import Testing
import TavoKit
import TavoTestSupport

@Suite("Local state, watching and import")
struct LocalStateTests {
    @Test func localStateIsPrivateEvenIfItWasWidened() async throws {
        try await withTemporaryDirectory { directory in
            let support = directory.appendingPathComponent("Tavo")
            let state = LocalState(
                collections: [LocalCollection(manifestID: UUID(), bookmark: Data([1, 2]), path: "/tmp/api", activeEnvironment: UUID(), overrides: [UUID().uuidString: "local"])],
                globals: [VariableBinding(name: "user", value: .literal("ada"))]
            )
            #expect(try LocalStorage.read(LocalState.self, named: LocalStorage.stateFileName, in: support) == nil)
            try LocalStorage.write(state, named: LocalStorage.stateFileName, in: support)
            let file = support.appendingPathComponent(LocalStorage.stateFileName)
            chmod(file.path, 0o644)
            chmod(support.path, 0o755)
            try LocalStorage.write(state, named: LocalStorage.stateFileName, in: support)
            #expect(try permissions(file) == 0o600)
            #expect(try permissions(support) == 0o700)
            #expect(try LocalStorage.read(LocalState.self, named: LocalStorage.stateFileName, in: support) == state)
        }
    }

    // MARK: Watching

    @Test(.timeLimit(.minutes(1)))
    func theWatcherReportsChangesAndEndsWhenStopped() async throws {
        try await withTemporaryDirectory { directory in
            let watcher = try #require(DirectoryWatcher(directory: directory, latency: 0.05))
            var changes = watcher.changes.makeAsyncIterator()
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("nested"), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: directory.appendingPathComponent("nested/a.request.json"))
            #expect(await changes.next() != nil)
            watcher.stop()
            // Drains at most the one buffered batch, then ends.
            if await changes.next() != nil { #expect(await changes.next() == nil) }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func theWatcherReportsTheRootBeingMoved() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let watcher = try #require(DirectoryWatcher(directory: root, latency: 0.05))
            defer { watcher.stop() }
            var changes = watcher.changes.makeAsyncIterator()
            try FileManager.default.moveItem(at: root, to: directory.appendingPathComponent("moved"))
            #expect(await changes.next() != nil)
        }
    }

    // MARK: Import

    @Test func dotEnvFilesAreParsedLikeShellsDo() throws {
        let text = """
            # comment
            export BASE_URL=https://api.example.test
            EMPTY=
            QUOTED="two words # not a comment"
            SINGLE='raw \\n stays'
            ESCAPED="line\\nbreak"
            INLINE=value # trailing comment
            BASE_URL=http://override.test
            """
        let variables = try VariableImport.parse(text)
        #expect(variables == [
            ImportedVariable(name: "BASE_URL", value: "http://override.test"),
            ImportedVariable(name: "EMPTY", value: ""),
            ImportedVariable(name: "QUOTED", value: "two words # not a comment"),
            ImportedVariable(name: "SINGLE", value: "raw \\n stays"),
            ImportedVariable(name: "ESCAPED", value: "line\nbreak"),
            ImportedVariable(name: "INLINE", value: "value"),
        ])
    }

    @Test func flatJSONObjectsImportAndNestedOnesAreRefused() throws {
        let variables = try VariableImport.parse(#"{"port": 8080, "debug": true, "api_key": "k", "none": null}"#)
        #expect(variables.map(\.name) == ["api_key", "debug", "none", "port"])
        #expect(variables.map(\.value) == ["k", "true", "", "8080"])
        #expect(variables.filter(\.looksSecret).map(\.name) == ["api_key"])
        #expect(throws: VariableImportError.self) { try VariableImport.parse(#"{"nested": {"a": 1}}"#) }
        #expect(throws: VariableImportError.self) { try VariableImport.parse("NO_EQUALS_SIGN") }
        #expect(throws: VariableImportError.self) { try VariableImport.parse(#"A="unclosed"#) }
    }
}

private func permissions(_ url: URL) throws -> Int {
    try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber).intValue & 0o777
}
