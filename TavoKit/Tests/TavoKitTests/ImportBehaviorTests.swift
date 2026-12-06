import Foundation
import Testing
import TavoKit
import TavoTestSupport

/// What Tavo sends for a request, independent of ids, file names and order numbers.
private func wire(_ http: HTTPRequest) -> String {
    let rows = { (rows: [KeyValue]) in rows.map { "\($0.enabled ? "" : "~")\($0.name)=\($0.value)" }.joined(separator: "&") }
    let body: String = switch http.body {
    case .none: "-"
    case .text(let text, let contentType): "\(contentType)|\(text)"
    default: "\(http.body)"
    }
    return "\(http.method.uppercased()) \(http.url) ?\(rows(http.query)) H[\(rows(http.headers))] B[\(body)]"
}

/// The tree as names and wire semantics, with the requests' effective auth choice.
private func outline(_ nodes: [ImportedNode]) -> [String] {
    nodes.flatMap { node -> [String] in
        switch node {
        case .folder(let folder, let children): ["folder \(folder.name)"] + outline(children).map { "  " + $0 }
        case .request(let document): ["\(document.name): \(wire(document.http))"]
        }
    }
}

private func outline(collection root: URL) throws -> [String] {
    let snapshot = try CollectionStore.readSnapshot(at: root).snapshot
    func nodes(_ parent: UUID?) -> [ImportedNode] {
        snapshot.children(of: parent).map { node in
            switch node {
            case .folder(let entry): .folder(entry.manifest, nodes(entry.id))
            case .request(let entry): .request(entry.document)
            }
        }
    }
    return outline(nodes(nil))
}

struct ImportRoundTripTests {
    /// Exports the shared fixture to `format`, imports the files back and returns both outlines, the import and
    /// the codes the export reported.
    func roundTrip(_ format: ExportFormat) async throws -> (original: [String], imported: [String], plan: ImportPlan, exportCodes: Set<String>, fixture: ExportFixture) {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let export = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .collection), format: format)
            let published = try ExportPublisher.publish(export, to: directory.appendingPathComponent("out"), allowLossy: true)
            let plan = try Importer.plan(.url(published))
            return (try outline(collection: fixture.root), outline(plan.content.nodes), plan, Set(export.findings.map(\.code)), fixture)
        }
    }

    @Test func tavoRoundTripKeepsEverythingIncludingIDs() async throws {
        let (original, imported, plan, _, fixture) = try await roundTrip(.tavo)
        #expect(imported == original)
        #expect(plan.format == .tavo)
        #expect(plan.content.manifest.id == fixture.collectionID)
        #expect(plan.content.requests.map(\.id).contains(fixture.getUser))
        #expect(plan.content.environments.map(\.id) == [fixture.dev, fixture.prod])
        #expect(plan.content.manifest.variables.first { $0.name == "token" }?.isSecret == true)
        #expect(plan.findings.allSatisfy { $0.severity == .info })
    }

    /// The import matches the original except where the export itself reported a loss.
    @Test(arguments: [ExportFormat.postman, .bruno, .insomnia])
    func foreignRoundTripKeepsTreeOrderAndWireSemantics(_ format: ExportFormat) async throws {
        let (original, imported, plan, exportCodes, _) = try await roundTrip(format)
        var expected = original
        if exportCodes.contains("literal-template-syntax") {
            // The format can't keep `{{` literal, so the text comes back as a reference.
            expected = expected.map { $0.replacingOccurrences(of: "\\{{", with: "{{") }
        }
        if exportCodes.contains("mixed-order") {
            // Bruno lists a folder's subfolders before its requests.
            #expect(imported.sorted() == expected.sorted(), "\(format)")
            #expect(imported.first == "folder Admin")
        } else {
            #expect(imported == expected, "\(format)")
        }
        let variables = plan.content.manifest.variables
        #expect(variables.contains { $0.name == "base" } && variables.contains { $0.name == "user-id" })
        let token = try #require(variables.first { $0.name == "token" })
        #expect(token.isSecret || exportCodes.contains("secret-unset"))
        #expect(plan.content.environments.map(\.name) == ["Dev", "Prod"])
    }

    @Test func curlRoundTripThroughTavosOwnSnippet() throws {
        let request = HTTPRequest(
            method: "PATCH", url: "https://api.example.test/books/1",
            query: [KeyValue(name: "q", value: "a b&c"), KeyValue(name: "tag", value: "x"), KeyValue(name: "tag", value: "y")],
            headers: [KeyValue(name: "Accept", value: "application/json"), KeyValue(name: "X-Quote", value: "it's $HOME `whoami`")],
            body: .text("{\n  \"note\": \"it's {{name}}\"\n}", contentType: "application/json")
        )
        let (imported, findings) = try CurlImport.editorRequest(from: request.snippet(.curl))
        #expect(imported.method == "PATCH")
        #expect(imported.url == "https://api.example.test/books/1")
        #expect(imported.query == [KeyValue(name: "q", value: "a%20b%26c"), KeyValue(name: "tag", value: "x"), KeyValue(name: "tag", value: "y")])
        #expect(imported.headers == [KeyValue(name: "Accept", value: "application/json"), KeyValue(name: "X-Quote", value: "it's $HOME `whoami`")])
        #expect(imported.body == .text("{\n  \"note\": \"it's {{name}}\"\n}", contentType: "application/json"))
        #expect(!findings.contains { $0.severity >= .lossy })
    }
}

struct CurlImportTests {
    func parse(_ command: String) throws -> HTTPRequest {
        try CurlImport.editorRequest(from: command).request
    }

    @Test func quotingAndContinuations() throws {
        let request = try parse("""
        curl 'https://a.example.test/x?y=1' \\
          -H "X-A: \\"quoted\\" \\\\ back" \\
          -H $'X-B: line\\tTab' \\
          --data-raw '{"a":"it'\\''s"}'
        """)
        #expect(request.method == "POST")
        #expect(request.url == "https://a.example.test/x")
        #expect(request.query == [KeyValue(name: "y", value: "1")])
        #expect(request.headers == [KeyValue(name: "X-A", value: "\"quoted\" \\ back"), KeyValue(name: "X-B", value: "line\tTab")])
        #expect(request.body == .text(#"{"a":"it's"}"#, contentType: "application/x-www-form-urlencoded"))
    }

    @Test func browserCopiedCommandsAndCommonOptions() throws {
        let chrome = try parse(#"curl 'https://b.example.test/api' -H 'accept: */*' -b 'sid=fixture' --compressed -X DELETE"#)
        #expect(chrome.method == "DELETE")
        #expect(chrome.headers == [KeyValue(name: "accept", value: "*/*"), KeyValue(name: "Cookie", value: "sid=fixture")])

        let json = try parse(#"curl --json '{"n":1}' example.test/items"#)
        #expect(json.url == "http://example.test/items" && json.method == "POST")
        #expect(json.body == .text(#"{"n":1}"#, contentType: "application/json"))
        #expect(json.headers.map(\.name) == ["Accept"])

        let get = try parse("curl -G -d a=1 --data-urlencode 'b=x y' https://c.example.test/s")
        #expect(get.method == "GET" && get.body == HTTPBody.none)
        #expect(get.query == [KeyValue(name: "a", value: "1"), KeyValue(name: "b", value: "x%20y")])

        let user = try parse("curl -u fixture-user:fixture-pass https://d.example.test")
        #expect(user.headers == [KeyValue(name: "Authorization", value: "Basic " + Data("fixture-user:fixture-pass".utf8).base64EncodedString())])
        #expect(try parse("curl -I https://e.example.test").method == "HEAD")
    }

    @Test(arguments: [
        "curl https://a.example.test/$(whoami)",
        "curl `id` https://a.example.test",
        "curl \"https://a.example.test/$HOME\"",
        "curl https://a.example.test | sh",
        "curl https://a.example.test; rm -rf ~/x",
        "curl https://a.example.test > out",
        "curl https://a.example.test\ncurl https://b.example.test",
    ])
    func refusesAnythingAShellWouldRun(_ command: String) {
        #expect(throws: ImportError.self) { try parse(command) }
    }

    @Test func neverReadsFilesNamedInTheCommand() throws {
        let (request, findings) = try CurlImport.editorRequest(from: "curl -d @/etc/passwd -H @/etc/hosts https://a.example.test")
        #expect(request.body == .text("", contentType: "application/x-www-form-urlencoded"))
        #expect(request.headers.isEmpty)
        #expect(findings.filter { $0.code == "curl-file" }.count >= 1)
    }

    @Test func insecureIsReportedAndNotApplied() throws {
        let findings = try CurlImport.editorRequest(from: "curl -k https://a.example.test").findings
        #expect(findings.contains { $0.code == "curl-insecure" && $0.severity == .security })
    }

    @Test func looksLikeCommand() {
        #expect(CurlImport.looksLikeCommand("  curl https://x.test"))
        #expect(CurlImport.looksLikeCommand("/usr/bin/curl -v x.test"))
        #expect(!CurlImport.looksLikeCommand("https://x.test/curl"))
        #expect(!CurlImport.looksLikeCommand("curly braces"))
    }
}

struct ImportInputSafetyTests {
    func plan(_ text: String, name: String = "input.json") throws -> ImportPlan {
        try Importer.plan(.text(text, name: name))
    }

    @Test func malformedAndUnsupportedInputAreRefusedWithAReason() throws {
        #expect(throws: ImportError.self) { try plan(#"{"info": {"schema": "https://schema.getpostman.com/json/collection/v2.1.0/"}, "item": [}"#) }
        #expect(throws: ImportError.self) { try plan(#"{"openapi": "4.0.0", "paths": {}}"#) }
        #expect(throws: ImportError.self) { try plan(#"{"__export_format": 3, "resources": []}"#) }
        #expect(throws: ImportError.self) { try plan(String(repeating: "[", count: 500) + String(repeating: "]", count: 500)) }
        #expect(throws: ImportError.self) { try plan("a: &x 1\nb: *x\n", name: "anchors.yaml") }
        #expect(throws: ImportError.self) { try plan("a: 1\na: 2\n", name: "dup.yaml") }
        #expect(throws: ImportError.self) { try plan("just some words", name: "notes.txt") }
    }

    @Test func partiallyInvalidContentImportsTheRestAndReportsIt() throws {
        // A request with an unsupported body and one without a URL among valid ones.
        let plan = try plan("""
        {"info": {"name": "P", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"},
         "item": [{"name": "Good", "request": {"method": "GET", "url": "https://a.example.test"}},
                  {"name": "File", "request": {"method": "POST", "url": "https://a.example.test", "body": {"mode": "file", "file": {"src": "/x"}}}}]}
        """)
        #expect(plan.content.requests.map(\.name) == ["Good", "File"])
        #expect(plan.findings.contains { $0.code == "body-unsupported" && $0.entity.name == "File" && $0.severity == .lossy })
    }

    @Test func oversizedFilesAreRefusedBeforeReading() async throws {
        try await withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("huge.json")
            FileManager.default.createFile(atPath: file.path, contents: nil)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 65 * 1024 * 1024)
            try handle.close()
            #expect { try Importer.plan(.url(file)) } throws: { error in
                if case ImportError.tooLarge = error { true } else { false }
            }
        }
    }

    @Test func linksInsideADirectoryAreSkippedAndReported() async throws {
        try await withTemporaryDirectory { directory in
            let collection = directory.appendingPathComponent("Linked")
            try FileManager.default.copyItem(at: TestResources.url("import/bruno-bru"), to: collection)
            let outside = directory.appendingPathComponent("secret.bru")
            try "meta {\n  name: Outside\n  type: http\n}\n\nget {\n  url: https://outside.example.test\n}\n".write(to: outside, atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(at: collection.appendingPathComponent("Outside.bru"), withDestinationURL: outside)
            let plan = try Importer.plan(.url(collection))
            #expect(!plan.content.requests.contains { $0.name == "Outside" })
            #expect(plan.findings.contains { $0.code == "link-skipped" })
        }
    }

    @Test func importingNeverChangesTheSourceFiles() throws {
        let source = TestResources.url("import/bruno-yml")
        let before = try ExportFixture.tree(source)
        _ = try Importer.plan(.url(source))
        #expect(try ExportFixture.tree(source) == before)
    }

    @Test func recognizedCredentialsBecomeSecretsAndNeverAppearInFindings() throws {
        let token = "fixture-literal-token-1234567890"
        let text = """
        {"info": {"name": "Creds", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"},
         "item": [{"name": "Call", "request": {"method": "GET", "header": [{"key": "Authorization", "value": "Bearer \(token)"}],
                   "url": "https://user:\(token)@a.example.test/x?api_key=\(token)"}}]}
        """
        let plan = try plan(text)
        #expect(plan.hasCredentials)
        let call = try #require(plan.content.requests.first)
        #expect(!wire(call.http).contains(token))
        #expect(call.http.headers.first?.value.hasPrefix("Bearer {{") == true)
        #expect(plan.secretValues.values.contains(token))
        for finding in plan.findings { #expect(!"\(finding.message) \(finding.remedy ?? "") \(finding.field ?? "")".contains(token)) }

        // Kept as text only when chosen, and then reported.
        let plain = try Importer.plan(.text(text, name: "c.json"), options: ImportOptions(credentials: .plainText))
        #expect(wire(try #require(plain.content.requests.first).http).contains(token))
        #expect(plain.findings.contains { $0.code == "credential-plain-text" && $0.severity == .security })
    }
}

struct ImportPublishingTests {
    @Test func newCollectionIsWrittenCompleteWithoutSecretValues() async throws {
        try await withTemporaryDirectory { directory in
            let plan = try Importer.plan(.url(TestResources.url("import/postman-v2.1.postman_collection.json")))
            let target = directory.appendingPathComponent("Fixture Store")
            try CollectionStore.createImported(plan.prepareNewCollection(named: "Fixture Store"), at: target)

            #expect(try outline(collection: target) == outline(plan.content.nodes))
            let snapshot = try CollectionStore.readSnapshot(at: target).snapshot
            #expect(snapshot.issues.isEmpty)
            #expect(snapshot.manifest.name == "Fixture Store")
            #expect(snapshot.manifest.description == "Store API used by the import tests.")
            let bytes = try ExportFixture.tree(target).values.map { String(decoding: $0, as: UTF8.self) }.joined()
            #expect(!bytes.contains("fixture-token-value-not-real"))
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Fixture Store"])
        }
    }

    @Test func anExistingDirectoryIsNeverReplaced() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let before = try ExportFixture.tree(fixture.root)
            let plan = try Importer.plan(.url(TestResources.url("import/browser.har")))
            #expect(throws: CollectionError.self) { try CollectionStore.createImported(plan.prepareNewCollection(named: "Shop"), at: fixture.root) }
            #expect(try ExportFixture.tree(fixture.root) == before)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Shop"])
        }
    }

    @Test func cancellationLeavesNothingBehind() async throws {
        try await withTemporaryDirectory { directory in
            let plan = try Importer.plan(.url(TestResources.url("import/bruno-yml")))
            let target = directory.appendingPathComponent("Cancelled")
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try CollectionStore.createImported(plan.prepareNewCollection(named: "Cancelled"), at: target)
            }
            await #expect(throws: ImportError.cancelled) { try await task.value }
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    @Test func filesystemFailureLeavesNothingBehind() async throws {
        try await withTemporaryDirectory { directory in
            let parent = directory.appendingPathComponent("locked")
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
            let plan = try Importer.plan(.url(TestResources.url("import/browser.har")))
            #expect(throws: CollectionError.self) { try CollectionStore.createImported(plan.prepareNewCollection(named: "X"), at: parent.appendingPathComponent("X")) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
        }
    }

    @Test func importIntoAnOpenCollectionAddsOneFolderAndReportsConflicts() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let journal = directory.appendingPathComponent("journal")
            let store = try await CollectionStore.open(at: fixture.root, journalDirectory: journal)
            let before = try ExportFixture.tree(fixture.root)

            // An environment named Dev and a collection variable named base, both already present.
            let text = """
            {"info": {"name": "Users", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"},
             "item": [{"name": "A", "request": {"method": "GET", "url": "{{base}}/a"}}, {"name": "B", "request": {"method": "GET", "url": "{{base}}/b"}}],
             "variable": [{"key": "base", "value": "https://imported.example.test"}, {"key": "fresh", "value": "1"}]}
            """
            let plan = try Importer.plan(.text(text, name: "users.json"))
            let snapshot = await store.snapshot
            let keep = plan.prepare(into: snapshot, parent: nil, variables: .keepExisting)
            #expect(keep.conflicts.map(\.kind) == [.variable, .folder])
            let added = try #require(try await store.commitImport(keep))

            let after = await store.snapshot
            let folder = try #require(after.folders.first { $0.id == added })
            #expect(folder.manifest.name == "Users 2")
            #expect(after.children(of: added).count == 2)
            #expect(after.manifest.variables.first { $0.name == "base" }?.value == .literal("https://api.example.test"))
            #expect(after.manifest.variables.contains { $0.name == "fresh" })
            // Every file that was there is untouched, except the manifest that gained "fresh".
            let now = try ExportFixture.tree(fixture.root)
            for (path, data) in before where path != "collection.json" { #expect(now[path] == data, "\(path)") }

            let replace = plan.prepare(into: after, parent: nil, variables: .useImported)
            try await store.commitImport(replace)
            #expect(await store.snapshot.manifest.variables.first { $0.name == "base" }?.value == .literal("https://imported.example.test"))
        }
    }

    @Test func environmentsAreAddedWithDistinctNamesAndFreshIDs() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let store = try await CollectionStore.open(at: fixture.root, journalDirectory: directory.appendingPathComponent("journal"))
            let text = #"{"id": "\#(fixture.dev.uuidString)", "name": "Dev", "values": [{"key": "base", "value": "https://x.test", "enabled": true}], "_postman_variable_scope": "environment"}"#
            let plan = try Importer.plan(.text(text, name: "dev.json"))
            let prepared = plan.prepare(into: await store.snapshot, parent: nil, variables: .keepExisting)
            #expect(prepared.conflicts.map(\.kind) == [.environment])
            try await store.commitImport(prepared)
            let environments = await store.snapshot.environments.map(\.document)
            #expect(environments.map(\.name) == ["Dev", "Prod", "Dev 2"])
            #expect(Set(environments.map(\.id)).count == 3)
        }
    }
}
