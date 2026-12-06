import Foundation

/// This Mac's private state: the collections in the workspace, with their local identity, selected
/// environment and local overrides, plus the global variables. Kept in `local.json` in the private
/// local directory, never in a collection. The app writes it; the CLI only reads it.
public struct LocalState: Codable, Hashable, Sendable {
    public var collections: [LocalCollection]
    public var globals: [VariableBinding]

    public init(collections: [LocalCollection] = [], globals: [VariableBinding] = []) {
        self.collections = collections
        self.globals = globals
    }

    /// The workspace entry for a collection directory, if this Mac knows it (preferring one in the sidebar).
    public func collection(atPath path: String) -> LocalCollection? {
        collections.first { $0.path == path && $0.inSidebar } ?? collections.first { $0.path == path }
    }
}

/// One collection in the workspace. `id` is its local identity: Keychain values, overrides and open
/// tabs are keyed by it, so two copies of the same collection never share them by accident.
public struct LocalCollection: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    /// The `id` in its collection.json, to recognize the collection after it moved.
    public var manifestID: UUID?
    public var bookmark: Data
    /// Canonical path where it was last found.
    public var path: String
    public var activeEnvironment: UUID?
    /// This Mac's values for shared literal bindings, keyed by binding id.
    public var overrides: [String: String]
    /// `false` once removed from the sidebar. The entry is kept so that adding the collection again
    /// finds its Keychain values, overrides and environment.
    public var inSidebar: Bool

    public init(id: UUID = UUID(), manifestID: UUID?, bookmark: Data, path: String, activeEnvironment: UUID? = nil,
                overrides: [String: String] = [:], inSidebar: Bool = true) {
        self.id = id
        self.manifestID = manifestID
        self.bookmark = bookmark
        self.path = path
        self.activeEnvironment = activeEnvironment
        self.overrides = overrides
        self.inSidebar = inSidebar
    }

    public var overrideValues: [UUID: String] {
        Dictionary(uniqueKeysWithValues: overrides.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } })
    }
}

/// Files in Tavo's private local directory (`~/Library/Application Support/Tavo`), written owner-only.
public enum LocalStorage {
    public static let stateFileName = "local.json"

    /// `TAVO_SUPPORT_DIRECTORY` overrides the location, for tests and isolated runs.
    /// Where the app records multi-file collection operations until they finish (ADR 0005).
    public static func journalDirectory(in support: URL) -> URL {
        support.appendingPathComponent("Journal", isDirectory: true)
    }

    public static func defaultDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["TAVO_SUPPORT_DIRECTORY"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Tavo", isDirectory: true)
    }

    /// Decodes a file, or returns `nil` if it doesn't exist.
    public static func read<T: Decodable>(_ type: T.Type, named name: String, in directory: URL) throws -> T? {
        let url = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    /// Atomically replaces a file, leaving it and the directory owner-only even if they were widened.
    public static func write(_ value: some Encodable, named name: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(directory.path, 0o700)
        let url = directory.appendingPathComponent(name)
        try CollectionFile.write(try CollectionFile.encode(value), to: url, replacing: FileManager.default.fileExists(atPath: url.path))
        chmod(url.path, 0o600)
    }
}
