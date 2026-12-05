import Foundation
import Testing
import TavoKit
@testable import Tavo

/// Writes a request straight to the collection, as another Tavo window or a teammate's commit would,
/// and brings the model up to date.
@MainActor
func addRequest(_ name: String, url: String, headers: [KeyValue] = [], to collection: WorkspaceCollection, in model: AppModel) async throws -> SidebarItem {
    let store = try #require(collection.store)
    let entry = try await store.save(RequestDocument(name: name, http: HTTPRequest(url: url, headers: headers)), allowingSensitiveValues: true)
    await model.refresh(collection)
    return .request(collection: collection.id, request: entry.id)
}

@MainActor
func fileURL(of item: SidebarItem, in collection: WorkspaceCollection) throws -> URL {
    guard case .request(_, let id) = item else { throw CancellationError() }
    let entry = try #require(collection.snapshot?.request(id))
    return URL(filePath: collection.path).appending(path: entry.relativePath)
}

/// Every file under a directory, for "this value appears nowhere" checks.
func allText(under directory: URL) throws -> String {
    guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return "" }
    var text = ""
    for case let url as URL in enumerator where (try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
        text += String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }
    return text
}
