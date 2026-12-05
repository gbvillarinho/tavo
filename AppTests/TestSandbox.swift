import Foundation
import TavoKit
import TavoTestSupport
@testable import Tavo

/// A temporary folder, an isolated defaults suite, a private support directory (local.json,
/// session.json, journal) and an in-memory Keychain for one test, all gone when the test ends.
/// Paths are canonical (`/private/var/…`), as the app reports them.
final class TestSandbox {
    let directory: URL
    let defaults: UserDefaults
    let secrets = InMemorySecrets()
    private let suite = "dev.tavo.tests.\(UUID().uuidString)"

    init() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "tavo-app-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = URL(filePath: try directory.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath!, directoryHint: .isDirectory)
        defaults = UserDefaults(suiteName: suite)!
    }

    var support: URL { directory.appending(path: "Support", directoryHint: .isDirectory) }

    /// A model as a new process would create it, sharing this sandbox's disk and Keychain.
    @MainActor
    func model() -> AppModel {
        AppModel(defaults: defaults, supportDirectory: support, secrets: secrets.store)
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
