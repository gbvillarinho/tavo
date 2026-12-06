import Foundation
import Testing
@testable import TavoKit
import TavoTestSupport

@Suite("Export publication")
struct ExportPublisherTests {
    /// A single-file export (Postman collection without environments).
    func filePlan(_ fixture: ExportFixture) throws -> ExportPlan {
        try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .collection, environments: EnvironmentInclusion.none), format: .postman)
    }

    func entries(_ directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    @Test func anExistingFolderIsNeverReplaced() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let destination = directory.appendingPathComponent("Out")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            try Data("mine".utf8).write(to: destination.appendingPathComponent("notes.txt"))
            let plan = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .collection), format: .tavo)

            #expect(throws: ExportError.self) { try ExportPublisher.publish(plan, to: destination, allowLossy: false) }
            #expect(throws: ExportError.self) { try ExportPublisher.publish(plan, to: destination, allowLossy: false, replacing: Fingerprint(Data())) }
            #expect(try entries(destination) == ["notes.txt"])
            #expect(try entries(directory) == ["Out", "Shop"], "no staging left behind")
        }
    }

    @Test func anExistingFileIsReplacedOnlyAsReviewed() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try filePlan(fixture)
            let destination = directory.appendingPathComponent("shop.json")
            try Data("old".utf8).write(to: destination)
            chmod(destination.path, 0o640)

            #expect(throws: ExportError.self) { try ExportPublisher.publish(plan, to: destination, allowLossy: true) }
            #expect(try Data(contentsOf: destination) == Data("old".utf8))

            guard case .existingFile(let reviewed) = ExportPublisher.inspect(destination) else { Issue.record("not a file"); return }
            try Data("changed meanwhile".utf8).write(to: destination)
            #expect(throws: ExportError.self) { try ExportPublisher.publish(plan, to: destination, allowLossy: true, replacing: reviewed) }
            #expect(try Data(contentsOf: destination) == Data("changed meanwhile".utf8))

            let current = Fingerprint(Data("changed meanwhile".utf8))
            try ExportPublisher.publish(plan, to: destination, allowLossy: true, replacing: current)
            #expect(try Data(contentsOf: destination) == plan.artifact.files[0].data)
            var info = stat()
            stat(destination.path, &info)
            #expect(info.st_mode & 0o777 == 0o640, "replacing keeps the file's permissions")
            #expect(try entries(directory) == ["Shop", "shop.json"])
        }
    }

    @Test func newOutputIsExclusive() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try filePlan(fixture)
            let destination = directory.appendingPathComponent("shop.json")
            try ExportPublisher.publish(plan, to: destination, allowLossy: true)
            #expect(throws: ExportError.self) { try ExportPublisher.publish(plan, to: destination, allowLossy: true) }
        }
    }

    @Test func destinationsThatOverlapTheSourceOrAreLinksAreRefused() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .collection), format: .tavo)
            let before = try ExportFixture.tree(fixture.root)
            #expect(throws: ExportError.self) { try ExportPublisher.publish(plan, to: fixture.root.appendingPathComponent("copy"), allowLossy: false) }
            #expect(throws: ExportError.self) { try ExportPublisher.publish(plan, to: fixture.root, allowLossy: false) }

            let link = directory.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory.appendingPathComponent("elsewhere"))
            #expect(throws: ExportError.self) { try ExportPublisher.publish(plan, to: link, allowLossy: false) }
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("elsewhere").path))
            #expect(try ExportFixture.tree(fixture.root) == before)
        }
    }

    @Test func cancellationBeforePublishingWritesNothing() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .collection), format: .tavo)
            let destination = directory.appendingPathComponent("Out")
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try ExportPublisher.publish(plan, to: destination, allowLossy: false)
            }
            await #expect(throws: (any Error).self) { try await task.value }
            #expect(try entries(directory) == ["Shop"])
        }
    }

    @Test func aFailedWriteLeavesTheDestinationAsItWas() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .collection), format: .tavo)
            let locked = directory.appendingPathComponent("locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
            chmod(locked.path, 0o555)
            defer { chmod(locked.path, 0o755) }
            #expect(throws: ExportError.self) { try ExportPublisher.publish(plan, to: locked.appendingPathComponent("Out"), allowLossy: false) }
            #expect(try entries(locked).isEmpty)
        }
    }
}
