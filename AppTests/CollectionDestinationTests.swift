import Foundation
import Testing
@testable import Tavo

struct CollectionDestinationTests {
    @Test func nameValidationPreventsTraversalAndInvalidNames() {
        for name in ["", "  ", ".", "..", "a/b", "a:b", "name\nnext"] {
            #expect(CollectionDestination.validationError(name) != nil)
        }
        for name in ["My API", "Backend v2", "produção", "  My API  "] {
            #expect(CollectionDestination.validationError(name) == nil)
        }
    }

    @Test func finderTagsAreAppliedToTheCollectionFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await CollectionDestination.setTags(["Tavo Test"], on: folder)
        let values = try folder.resourceValues(forKeys: [.tagNamesKey])
        #expect(values.tagNames == ["Tavo Test"])
    }

    @Test func defaultParentIsCreatedWithoutChangingExistingContents() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appending(path: "Tavo/Collections")
        try await CollectionDestination.prepareDefault(parent)
        let existing = parent.appending(path: "existing.txt")
        try Data("keep".utf8).write(to: existing)
        try await CollectionDestination.prepareDefault(parent)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "keep")
    }
}
