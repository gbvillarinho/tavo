import Foundation
import Testing
@testable import TavoKit
import TavoTestSupport

@Suite("Native export")
struct NativeExportTests {
    func publish(_ plan: ExportPlan, in directory: URL, name: String = "Out") throws -> URL {
        try ExportPublisher.publish(plan, to: directory.appendingPathComponent(name), allowLossy: false)
    }

    /// Folders and requests in display order with their parents, for comparing two collections.
    func outline(_ snapshot: CollectionSnapshot, parent: UUID? = nil) -> [String] {
        snapshot.children(of: parent).flatMap { node -> [String] in
            switch node {
            case .folder(let f): ["folder \(f.id) in \(parent?.uuidString ?? "root")"] + outline(snapshot, parent: f.id)
            case .request(let r): ["request \(r.id) in \(parent?.uuidString ?? "root")"]
            }
        }
    }

    @Test func wholeCollectionReopensWithTheSameDefinitions() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let before = try ExportFixture.tree(fixture.root)
            let source = try ExportSource.capture(collection: fixture.root, scope: .collection)
            let plan = try Exporter.plan(source, format: .tavo)
            #expect(plan.blockers(allowLossy: false).isEmpty, "\(plan.findings)")
            let output = try publish(plan, in: directory)

            let original = try CollectionStore.readSnapshot(at: fixture.root).snapshot
            let copy = try CollectionStore.readSnapshot(at: output).snapshot
            #expect(copy.issues.isEmpty)
            #expect(copy.manifest == original.manifest)
            #expect(outline(copy) == outline(original))
            for folder in original.folders { #expect(copy.folder(folder.id)?.manifest == folder.manifest) }
            for request in original.requests { #expect(copy.request(request.id)?.document == request.document) }
            #expect(copy.environments.map(\.document) == original.environments.map(\.document))
            // The source is read, never written.
            #expect(try ExportFixture.tree(fixture.root) == before)
        }
    }

    @Test func outputIsDeterministic() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            for format in [ExportFormat.tavo, .postman, .insomnia, .bruno] {
                let first = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .collection), format: format)
                let second = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .collection), format: format)
                #expect(first.artifact == second.artifact, "\(format)")
                #expect(first.findings == second.findings, "\(format)")
            }
        }
    }

    @Test func folderSubsetKeepsItsAncestorsAndTheCollectionSettings() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let source = try ExportSource.capture(collection: fixture.root, scope: .folder(fixture.deep))
            #expect(source.contextFolders == [fixture.users])
            #expect(source.environments.isEmpty, "subsets include no environments by default")
            let plan = try Exporter.plan(source, format: .tavo)
            #expect(plan.summary == ExportSummary(folders: 1, requests: 1, environments: 0, contextFolders: 1, files: 4))
            let copy = try CollectionStore.readSnapshot(at: try publish(plan, in: directory)).snapshot

            #expect(copy.manifest.id == fixture.collectionID)
            #expect(copy.manifest.variables.count == 6, "collection variables come along")
            #expect(Set(copy.folders.map(\.id)) == [fixture.users, fixture.deep])
            #expect(copy.requests.map(\.id) == [fixture.create])
            #expect(copy.request(fixture.create)?.parent == fixture.deep)
            #expect(copy.folder(fixture.users)?.manifest.auth == Auth.none, "inherited settings are kept")
        }
    }

    @Test func requestSubsetWithChosenEnvironment() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let source = try ExportSource.capture(collection: fixture.root, scope: .request(fixture.purge), environments: .only([fixture.prod]))
            let copy = try CollectionStore.readSnapshot(at: try publish(try Exporter.plan(source, format: .tavo), in: directory)).snapshot
            #expect(copy.requests.map(\.id) == [fixture.purge])
            #expect(copy.request(fixture.purge)?.document.http.method == "purge")
            #expect(copy.folders.map(\.id) == [fixture.admin])
            #expect(copy.environments.map(\.id) == [fixture.prod])
            #expect(copy.environments.first?.document.confirmBeforeSending == true)
        }
    }

    @Test func environmentsExportAsCanonicalFiles() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let one = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .environments([fixture.dev])), format: .tavo)
            #expect(one.artifact.layout == .file)
            #expect(one.artifact.suggestedName == "dev.env.json")
            // Canonical bytes, identical to the file Tavo wrote.
            #expect(one.artifact.files[0].data == (try Data(contentsOf: fixture.root.appendingPathComponent("environments/dev.env.json"))))
            // A secret binding is written as it is stored: name and id, never a value.
            let text = String(decoding: one.artifact.files[0].data, as: UTF8.self)
            #expect(text.contains("\"secret\" : true"))

            let both = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .environments([fixture.prod, fixture.dev])), format: .tavo)
            #expect(both.artifact.layout == .directory)
            #expect(both.artifact.files.map(\.path) == ["prod.env.json", "dev.env.json"])
        }
    }

    @Test func unknownContentInTheSelectionBlocksEveryFormat() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            var text = try String(contentsOf: fixture.root.appendingPathComponent("users/deep/create.request.json"), encoding: .utf8)
            text = text.replacingOccurrences(of: "\"name\" : \"Create\"", with: "\"name\" : \"Create\", \"script\" : \"x\"")
            try fixture.writeRaw(text, "users/deep/create.request.json")

            for format in [ExportFormat.tavo, .postman, .bruno, .insomnia] {
                let plan = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .folder(fixture.users)), format: format)
                #expect(plan.blockers(allowLossy: true).contains { $0.code == "unsupported-content" && $0.severity == .fatal }, "\(format)")
            }
            // Outside the selection it doesn't matter.
            let admin = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .folder(fixture.admin)), format: .tavo)
            #expect(admin.blockers(allowLossy: false).isEmpty)
        }
    }

    @Test func aSkippedFileInTheSelectionBlocks() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            try fixture.writeRaw("{ not json", "users/broken.request.json")
            let users = try ExportSource.capture(collection: fixture.root, scope: .folder(fixture.users))
            #expect(users.findings.contains { $0.code == "unreadable-file" && $0.field == "users/broken.request.json" })
            #expect(try ExportSource.capture(collection: fixture.root, scope: .collection).findings.contains { $0.code == "unreadable-file" })
            #expect(try ExportSource.capture(collection: fixture.root, scope: .folder(fixture.admin)).findings.isEmpty)
        }
    }

    @Test func anUnrecoveredOperationBlocks() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let journal = directory.appendingPathComponent("journal")
            try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
            let record = JournalRecord(id: UUID(), root: fixture.root.resolvingSymlinksInPath().path, steps: [])
            try JSONEncoder().encode(record).write(to: journal.appendingPathComponent("\(record.id).json"))
            let source = try ExportSource.capture(collection: fixture.root, scope: .collection, journalDirectory: journal)
            #expect(source.findings.map(\.code) == ["interrupted-operation"])
        }
    }

    @Test func aSelectionThatNoLongerExistsIsReported() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            #expect(throws: ExportError.self) { try ExportSource.capture(collection: fixture.root, scope: .folder(UUID())) }
            #expect(throws: ExportError.self) { try ExportSource.capture(collection: fixture.root, scope: .collection, environments: .only([UUID()])) }
            #expect(throws: ExportError.self) { try ExportSource.capture(collection: directory, scope: .collection) }
        }
    }

    @Test func changesAfterCaptureStopPublication() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .folder(fixture.users)), format: .tavo)

            // An edit to a selected file.
            let path = fixture.root.appendingPathComponent("users/get-user.request.json")
            let original = try Data(contentsOf: path)
            try (original + Data(" ".utf8)).write(to: path)
            #expect(throws: ExportError.self) { try publish(plan, in: directory, name: "A") }
            try original.write(to: path)

            // A new request inside the selection.
            try fixture.put(RequestDocument(name: "New", http: HTTPRequest(url: "https://api.example.test/new")), "users/new.request.json")
            #expect(throws: ExportError.self) { try publish(plan, in: directory, name: "B") }
            try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("users/new.request.json"))

            // A change outside the selection doesn't matter.
            try fixture.put(RequestDocument(name: "Elsewhere", http: HTTPRequest(url: "https://api.example.test/e")), "admin/elsewhere.request.json")
            #expect(throws: Never.self) { try publish(plan, in: directory, name: "C") }
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("A").path))
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("B").path))
        }
    }
}
