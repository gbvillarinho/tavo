import Foundation
import Testing
@testable import TavoKit
import TavoTestSupport

@Suite("Collection operations and recovery")
struct CollectionOperationsTests {
    struct Fixture {
        let root: URL
        let journal: URL
        let store: CollectionStore
        let ids: [String: UUID]
    }

    /// Root: A (1024), B (1025), folder F (2048) holding C (1024) and D (1025). A and B leave no gap,
    /// so inserting between them renumbers siblings: a multi-step operation.
    func fixture(in directory: URL) async throws -> Fixture {
        let root = directory.appendingPathComponent("api")
        let journal = directory.appendingPathComponent("journal")
        _ = try await CollectionStore.create(at: root, name: "API")
        var ids: [String: UUID] = [:]
        for name in ["A", "B", "F", "C", "D", "E"] { ids[name] = UUID() }
        func request(_ name: String, _ order: Int) -> String {
            #"{"schemaVersion": 1, "id": "\#(ids[name]!)", "name": "\#(name)", "order": \#(order), "protocol": "http", "http": {"url": "http://x/\#(name)"}}"#
        }
        try write(request("A", 1024), "a.request.json", in: root)
        try write(request("B", 1025), "b.request.json", in: root)
        try write(#"{"schemaVersion": 1, "id": "\#(ids["F"]!)", "name": "F", "order": 2048}"#, "f/folder.json", in: root)
        try write(request("C", 1024), "f/c.request.json", in: root)
        try write(request("D", 1025), "f/d.request.json", in: root)
        try write(#"{"schemaVersion": 1, "id": "\#(ids["E"]!)", "name": "E", "order": 0}"#, "environments/e.env.json", in: root)
        let store = try await CollectionStore.open(at: root, journalDirectory: journal)
        return Fixture(root: root, journal: journal, store: store, ids: ids)
    }

    enum Operation: String, CaseIterable, Sendable {
        case moveAcrossFolders, reorderWithinFolder, moveFolder, duplicateRequest, duplicateFolder, createFolder, moveEnvironment

        /// Uninterrupted preparation, so the operation proper has something to move.
        func setUp(_ f: Fixture) async throws {
            switch self {
            case .moveFolder: try await f.store.createFolder(named: "Target", in: nil)
            case .moveEnvironment: try await f.store.saveEnvironment(EnvironmentDocument(name: "Z"))
            default: break
            }
        }

        func run(_ f: Fixture) async throws {
            switch self {
            case .moveAcrossFolders: try await f.store.move(f.ids["C"]!, to: nil, at: 1)
            case .reorderWithinFolder: try await f.store.move(f.ids["D"]!, to: f.ids["F"]!, at: 0)
            case .moveFolder:
                let target = try #require(await f.store.snapshot.folders.first { $0.manifest.name == "Target" })
                try await f.store.move(f.ids["F"]!, to: target.id, at: 0)
            case .duplicateRequest: try await f.store.duplicateRequest(f.ids["A"]!)
            case .duplicateFolder: try await f.store.duplicateFolder(f.ids["F"]!)
            case .createFolder: try await f.store.createFolder(named: "New", in: f.ids["F"]!)
            case .moveEnvironment: try await f.store.moveEnvironment(f.ids["E"]!, to: 1)
            }
        }
    }

    /// Every file and directory under the root (hidden ones included), with file bytes.
    func tree(_ root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]))
        for case let url as URL in enumerator {
            let path = String(url.path.dropFirst(root.path.count + 1))
            result[path] = (try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true) ? Data() : try Data(contentsOf: url)
        }
        return result
    }

    /// A crash before the last step is undone exactly: recovery restores the bytes from before the
    /// operation. A crash after every step, with only the record left to remove, keeps the result.
    @Test(arguments: Operation.allCases)
    func aCrashAtAnyStepRecoversToACommittedState(_ operation: Operation) async throws {
        // For each crash point: (restored to before, kept as at the crash).
        var outcomes: [(restored: Bool, kept: Bool)] = []
        while true {
            let crashPoint = outcomes.count
            let outcome = try await withTemporaryDirectory { directory -> (restored: Bool, kept: Bool)? in
                let f = try await fixture(in: directory)
                try await operation.setUp(f)
                let before = try tree(f.root)
                await f.store.simulateCrash(afterSteps: crashPoint)
                do {
                    try await operation.run(f)
                    return nil
                } catch is SimulatedCrash {}
                let atCrash = try tree(f.root)

                let reopened = try await CollectionStore.open(at: f.root, journalDirectory: f.journal)
                let issues = try await reopened.recoverInterruptedOperations()
                #expect(issues.isEmpty, "crash after \(crashPoint) steps")
                let after = try tree(f.root)
                #expect(!after.keys.contains { $0.hasSuffix(".tavo-staging") || $0.contains(".tavo-staging/") })
                #expect(((try? FileManager.default.contentsOfDirectory(atPath: f.journal.path)) ?? []).isEmpty)
                return (after == before, after == atCrash && atCrash != before)
            }
            guard let outcome else { break }
            outcomes.append(outcome)
            try #require(outcomes.count < 20)
        }
        // At least one step, plus the point where every step was applied.
        try #require(outcomes.count >= 2)
        for (steps, outcome) in outcomes.dropLast().enumerated() {
            #expect(outcome.restored, "crash after \(steps) steps")
        }
        #expect(outcomes.last?.kept == true, "crash after all \(outcomes.count - 1) steps")
    }

    @Test func recoveryLeavesFilesChangedAfterTheCrashAlone() async throws {
        try await withTemporaryDirectory { directory in
            let f = try await fixture(in: directory)
            // Renumber B, renumber F, rename C: stop before C's order is written.
            await f.store.simulateCrash(afterSteps: 3)
            await #expect(throws: SimulatedCrash.self) { try await f.store.move(f.ids["C"]!, to: nil, at: 1) }
            let b = f.root.appendingPathComponent("b.request.json")
            let external = try String(contentsOf: b, encoding: .utf8).replacingOccurrences(of: "\"B\"", with: "\"B edited elsewhere\"")
            try external.write(to: b, atomically: true, encoding: .utf8)

            let reopened = try await CollectionStore.open(at: f.root, journalDirectory: f.journal)
            let issues = try await reopened.recoverInterruptedOperations()
            #expect(issues.map(\.path) == ["b.request.json"])
            #expect(try String(contentsOf: b, encoding: .utf8) == external)
            // The other steps were undone: C is back in its folder.
            #expect(await reopened.snapshot.request(f.ids["C"]!)?.relativePath == "f/c.request.json")
        }
    }

    @Test func aChangeFoundBeforeTheFirstStepMeansNothingIsWritten() async throws {
        try await withTemporaryDirectory { directory in
            let f = try await fixture(in: directory)
            try write(#"{"schemaVersion": 1, "id": "\#(f.ids["B"]!)", "name": "B changed", "order": 1025, "protocol": "http"}"#, "b.request.json", in: f.root)
            let before = try tree(f.root)
            await #expect(throws: CollectionError.modifiedExternally(path: "b.request.json")) { try await f.store.move(f.ids["C"]!, to: nil, at: 1) }
            #expect(try tree(f.root) == before)
            #expect(((try? FileManager.default.contentsOfDirectory(atPath: f.journal.path)) ?? []).isEmpty)
        }
    }

    @Test func theJournalHoldsNoFileContentsAndIsPrivate() async throws {
        try await withTemporaryDirectory { directory in
            let f = try await fixture(in: directory)
            var document = try #require(await f.store.snapshot.request(f.ids["C"]!)).document
            document.http.headers = [KeyValue(name: "Authorization", value: "Bearer journal-s3cr3t")]
            try await f.store.save(document, allowingSensitiveValues: true)
            try await f.store.reload()

            await f.store.simulateCrash(afterSteps: 3)
            await #expect(throws: SimulatedCrash.self) { try await f.store.move(f.ids["C"]!, to: nil, at: 1) }
            let record = try #require(try FileManager.default.contentsOfDirectory(at: f.journal, includingPropertiesForKeys: nil).first)
            #expect(!(try String(contentsOf: record, encoding: .utf8)).contains("journal-s3cr3t"))
            let mode = try #require(FileManager.default.attributesOfItem(atPath: record.path)[.posixPermissions] as? NSNumber).intValue & 0o777
            #expect(mode == 0o600)
        }
    }

    // MARK: Behavior

    @Test func movedAndReorderedItemsKeepTheirIdsAndLandWhereAsked() async throws {
        try await withTemporaryDirectory { directory in
            let f = try await fixture(in: directory)
            try await f.store.move(f.ids["C"]!, to: nil, at: 1)
            let root = await f.store.snapshot.children(of: nil).map(\.id)
            #expect(root == [f.ids["A"]!, f.ids["C"]!, f.ids["B"]!, f.ids["F"]!])
            #expect(await f.store.snapshot.request(f.ids["C"]!)?.relativePath == "c.request.json")

            try await f.store.move(f.ids["F"]!, to: nil, at: 0)
            #expect(await f.store.snapshot.children(of: nil).first?.id == f.ids["F"]!)
            await #expect(throws: CollectionError.self) { try await f.store.move(f.ids["F"]!, to: f.ids["F"]!, at: 0) }
        }
    }

    @Test func duplicatesGetNewIdsAndSitAfterTheOriginal() async throws {
        try await withTemporaryDirectory { directory in
            let f = try await fixture(in: directory)
            let copy = try await f.store.duplicateFolder(f.ids["F"]!)
            let snapshot = await f.store.snapshot
            #expect(copy.manifest.name == "F copy")
            #expect(snapshot.children(of: nil).map(\.id).suffix(2) == [f.ids["F"]!, copy.id])
            let copied = snapshot.children(of: copy.id)
            #expect(copied.count == 2)
            #expect(Set(copied.map(\.id)).isDisjoint(with: [f.ids["C"]!, f.ids["D"]!]))
            #expect(snapshot.issues.isEmpty)

            let request = try await f.store.duplicateRequest(f.ids["A"]!)
            #expect(request.document.name == "A copy")
            #expect(await f.store.snapshot.children(of: nil).map(\.id).prefix(2) == [f.ids["A"]!, request.id])
        }
    }

    @Test func trashedItemsLeaveTheCollection() async throws {
        try await withTemporaryDirectory { directory in
            let f = try await fixture(in: directory)
            let trashed = try #require(try await f.store.trash(f.ids["F"]!))
            defer { try? FileManager.default.removeItem(at: trashed) }
            #expect(await f.store.snapshot.folder(f.ids["F"]!) == nil)
            #expect(await f.store.snapshot.request(f.ids["C"]!) == nil)
            #expect(FileManager.default.fileExists(atPath: trashed.appendingPathComponent("c.request.json").path))
        }
    }
}
