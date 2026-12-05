import Foundation
import Testing
import TavoKit
@testable import Tavo

@MainActor
struct CollectionRequestCreationTests {
    @Test func createsAndOpensDistinctRequestsInTheChosenLocation() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let session = WindowSession(id: UUID())
        let first = try #require(await model.createRequest(in: nil, of: collection, session: session))
        #expect(session.selection == first)
        #expect(model.editor(for: first)?.isScratch == false)
        let folder = try #require(await model.createFolder(named: "Users", in: nil, of: collection))
        let second = try #require(await model.createRequest(in: folder, of: collection, session: session))
        #expect(first != second)
        #expect(session.selection == second)
        guard case .request(_, let id) = second else { Issue.record("Expected a saved request"); return }
        #expect(collection.snapshot?.request(id)?.parent == folder)
        #expect(collection.snapshot?.requests.count == 2)
        let reopened = try await CollectionStore.open(at: URL(filePath: collection.path))
        #expect(await reopened.snapshot.requests.count == 2)
    }

    @Test func missingFolderDoesNotCreateOrOpenARequest() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let session = WindowSession(id: UUID())
        #expect(await model.createRequest(in: UUID(), of: collection, session: session) == nil)
        #expect(collection.snapshot?.requests.isEmpty == true)
        #expect(session.selection == nil)
        #expect(model.alertMessage != nil)
    }
}
