import Foundation
import TavoKit
@testable import Tavo

/// A temporary folder and an isolated defaults suite for one test, both removed when the test ends.
/// Paths are canonical (`/private/var/…`), as the app reports them.
final class TestSandbox {
    let directory: URL
    let defaults: UserDefaults
    private let suite = "dev.tavo.tests.\(UUID().uuidString)"

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "tavo-app-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = URL(filePath: try directory.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath!, directoryHint: .isDirectory)
        defaults = UserDefaults(suiteName: suite)!
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }

    @MainActor
    func requestFiles(in collection: WorkspaceCollection) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: URL(filePath: collection.path), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".request.json") }
    }
}

@MainActor
func scratchEditor(url: String = "") -> RequestEditor {
    let document = RequestDocument(name: "Untitled Request", http: HTTPRequest(url: url))
    return RequestEditor(item: .scratch(document.id), document: document, saved: nil, restriction: nil)
}
