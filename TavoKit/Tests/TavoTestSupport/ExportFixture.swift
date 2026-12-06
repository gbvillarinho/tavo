import Foundation
import TavoKit

/// A synthetic collection that exercises export: mixed sibling order with a tie, nested folders, both
/// auth choices, duplicate, disabled and empty bindings, secrets shadowing literals, a custom method,
/// repeated headers, disabled rows, templates and dynamic values. Every value is invented; hosts use the
/// reserved `.test` domain. Files are written directly (sorted keys, like Tavo) so orders can tie.
public struct ExportFixture: Sendable {
    public let root: URL
    public let collectionID: UUID
    public let users: UUID
    public let deep: UUID
    public let admin: UUID
    public let health: UUID
    public let zeta: UUID
    public let getUser: UUID
    public let create: UUID
    public let purge: UUID
    public let dev: UUID
    public let prod: UUID

    /// Root order: Zeta (512), Admin folder (1024) and Health (1024, tie: name decides), Users folder (2048).
    /// Users: Get user (1024), Deep folder (2048) holding Create; Admin holds Purge.
    public static func make(in directory: URL, name: String = "Shop") throws -> ExportFixture {
        let fixture = ExportFixture(
            root: directory.appendingPathComponent(name), collectionID: UUID(), users: UUID(), deep: UUID(), admin: UUID(),
            health: UUID(), zeta: UUID(), getUser: UUID(), create: UUID(), purge: UUID(), dev: UUID(), prod: UUID()
        )
        try fixture.write()
        return fixture
    }

    private func write() throws {
        try put(CollectionManifest(id: collectionID, name: "Shop", auth: .none, variables: [
            VariableBinding(name: "base", value: .literal("https://api.example.test"), description: "API root"),
            VariableBinding(name: "token", value: .secret),
            VariableBinding(name: "empty", value: .literal("")),
            VariableBinding(name: "legacy", value: .literal("old"), enabled: false),
            VariableBinding(name: "base", value: .literal("https://shadowed.example.test")),
            VariableBinding(name: "user-id", value: .literal("42")),
        ]), "collection.json")

        try put(RequestDocument(id: zeta, name: "Zeta", order: 512, auth: .inherit, http: HTTPRequest(url: "{{base}}/zeta")), "zeta.request.json")
        try put(FolderManifest(id: admin, name: "Admin", order: 1024, auth: .inherit), "admin/folder.json")
        try put(RequestDocument(id: purge, name: "Purge", order: 1024, http: HTTPRequest(method: "purge", url: "{{base}}/cache")), "admin/purge.request.json")
        try put(RequestDocument(id: health, name: "Health", order: 1024, auth: .none, http: HTTPRequest(url: "https://api.example.test/health")), "health.request.json")
        try put(FolderManifest(id: users, name: "Users", order: 2048, auth: .none), "users/folder.json")
        try put(RequestDocument(id: getUser, name: "Get user", order: 1024, http: HTTPRequest(
            url: "{{base}}/users/{{user-id}}",
            query: [KeyValue(name: "fields", value: "id,name"), KeyValue(name: "tag", value: "a"), KeyValue(name: "tag", value: ""),
                    KeyValue(name: "debug", value: "1", enabled: false)],
            headers: [KeyValue(name: "Authorization", value: "Bearer {{token}}"), KeyValue(name: "Accept", value: "application/json"),
                      KeyValue(name: "X-Trace", value: "{{$uuid}}"), KeyValue(name: "X-Off", value: "1", enabled: false)]
        )), "users/get-user.request.json")
        try put(FolderManifest(id: deep, name: "Deep", order: 2048), "users/deep/folder.json")
        try put(RequestDocument(id: create, name: "Create", order: 1024, http: HTTPRequest(
            method: "POST", url: "{{base}}/users",
            headers: [KeyValue(name: "Content-Type", value: "application/json")],
            body: .text(#"{"name": "{{name}}", "literal": "\{{kept}}"}"#, contentType: "application/json")
        )), "users/deep/create.request.json")

        try put(EnvironmentDocument(id: dev, name: "Dev", order: 1024, variables: [
            VariableBinding(name: "base", value: .literal("http://localhost:8080")),
            VariableBinding(name: "token", value: .secret, description: "Personal token"),
            VariableBinding(name: "name", value: .literal("Ada")),
        ]), "environments/dev.env.json")
        try put(EnvironmentDocument(id: prod, name: "Prod", order: 2048, confirmBeforeSending: true, variables: [
            VariableBinding(name: "base", value: .literal("")),
        ]), "environments/prod.env.json")
    }

    /// Writes `value` as a collection file at `path` below the root.
    public func put(_ value: some Encodable, _ path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try writeRaw(String(decoding: try encoder.encode(value), as: UTF8.self) + "\n", path)
    }

    public func writeRaw(_ text: String, _ path: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// Every file below `url` with its bytes, keyed by relative path, hidden files included.
    public static func tree(_ url: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let base = url.resolvingSymlinksInPath().path
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey]) else { return [:] }
        for case let file as URL in enumerator where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            let path = String(file.resolvingSymlinksInPath().path.dropFirst(base.count + 1))
            result[path] = try Data(contentsOf: file)
        }
        return result
    }
}
