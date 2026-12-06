import Foundation

public enum CollectionError: Error, Equatable, LocalizedError {
    case notACollection(path: String)
    case invalidFile(path: String, reason: String)
    case newerSchema(path: String, version: Int)
    case alreadyExists(path: String)
    case readOnly(path: String, reason: String)
    case modifiedExternally(path: String)
    case missing(path: String)
    case containsSensitiveValues([String])
    case unknownFolder(UUID)
    case unknownItem(UUID)
    case invalidMove(String)
    case writeFailed(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .notACollection(let path):
            "“\(path)” is not a Tavo collection: it has no readable collection.json."
        case .invalidFile(let path, let reason):
            "“\(path)” could not be read: \(reason)"
        case .newerSchema(let path, let version):
            "“\(path)” uses schema version \(version), which needs a newer version of Tavo. It was left unchanged."
        case .alreadyExists(let path):
            "“\(path)” already exists. Choose another name or location."
        case .readOnly(let path, let reason):
            "“\(path)” can't be saved: \(reason)"
        case .modifiedExternally(let path):
            "“\(path)” was changed outside Tavo since it was opened. Your edits were not saved and the file was left unchanged."
        case .missing(let path):
            "“\(path)” was moved or deleted outside Tavo. Your edits were not saved."
        case .containsSensitiveValues(let names):
            "These values may be credentials and would be written in plain text: \(names.joined(separator: ", "))."
        case .unknownFolder:
            "The destination folder is no longer part of the collection."
        case .unknownItem:
            "The item is no longer part of the collection."
        case .invalidMove(let reason):
            reason
        case .writeFailed(let path, let reason):
            "“\(path)” could not be saved: \(reason)"
        }
    }
}

/// Why an entry is loaded but must not be written (and, for unsupported content, not sent).
public enum Restriction: Hashable, Sendable, CustomStringConvertible {
    case symbolicLink
    case duplicateID
    case unsupportedContent([String])

    public var description: String {
        switch self {
        case .symbolicLink: "it is a symbolic link, which Tavo does not write through."
        case .duplicateID: "another file in the collection has the same id."
        case .unsupportedContent(let keys):
            "it contains content this version of Tavo does not understand (\(keys.joined(separator: ", ")))."
        }
    }
}

public struct CollectionIssue: Hashable, Sendable {
    public var path: String
    public var message: String

    public init(path: String, message: String) {
        self.path = path
        self.message = message
    }
}

public struct FolderEntry: Hashable, Sendable, Identifiable {
    public var manifest: FolderManifest
    public var parent: UUID?
    /// Path of its `folder.json`.
    public var relativePath: String
    public var restriction: Restriction?
    public var fingerprint: Fingerprint
    public var id: UUID { manifest.id }

    /// Path of the folder's directory.
    public var directoryPath: String { (relativePath as NSString).deletingLastPathComponent }
}

public struct RequestEntry: Hashable, Sendable, Identifiable {
    public var document: RequestDocument
    public var parent: UUID?
    public var relativePath: String
    public var restriction: Restriction?
    public var fingerprint: Fingerprint
    public var id: UUID { document.id }

    /// Sending ignores nothing: content this version doesn't understand blocks execution.
    public var canSend: Bool {
        if case .unsupportedContent = restriction { return false }
        return true
    }
}

public struct EnvironmentEntry: Hashable, Sendable, Identifiable {
    public var document: EnvironmentDocument
    public var relativePath: String
    public var restriction: Restriction?
    public var fingerprint: Fingerprint
    public var id: UUID { document.id }

    public init(document: EnvironmentDocument, relativePath: String, restriction: Restriction? = nil, fingerprint: Fingerprint) {
        self.document = document
        self.relativePath = relativePath
        self.restriction = restriction
        self.fingerprint = fingerprint
    }
}

public enum CollectionNode: Hashable, Sendable, Identifiable {
    case folder(FolderEntry)
    case request(RequestEntry)

    public var id: UUID {
        switch self {
        case .folder(let folder): folder.id
        case .request(let request): request.id
        }
    }

    var sortKey: (Int, String, String) {
        switch self {
        case .folder(let f): (f.manifest.order, f.manifest.name.lowercased(), f.id.uuidString)
        case .request(let r): (r.document.order, r.document.name.lowercased(), r.id.uuidString)
        }
    }
}

/// An immutable view of a collection as last read or written by its store.
public struct CollectionSnapshot: Hashable, Sendable {
    public var root: URL
    public var manifest: CollectionManifest
    public var manifestRestriction: Restriction?
    public var manifestFingerprint: Fingerprint
    public var folders: [FolderEntry]
    public var requests: [RequestEntry]
    /// In display order.
    public var environments: [EnvironmentEntry]
    /// Files that were skipped or are restricted, with the reason.
    public var issues: [CollectionIssue]

    public init(
        root: URL, manifest: CollectionManifest, manifestRestriction: Restriction? = nil, manifestFingerprint: Fingerprint,
        folders: [FolderEntry] = [], requests: [RequestEntry] = [], environments: [EnvironmentEntry] = [], issues: [CollectionIssue] = []
    ) {
        self.root = root
        self.manifest = manifest
        self.manifestRestriction = manifestRestriction
        self.manifestFingerprint = manifestFingerprint
        self.folders = folders
        self.requests = requests
        self.environments = environments
        self.issues = issues
    }

    /// Folders and requests directly inside `folder` (`nil` for the root), in display order.
    public func children(of folder: UUID?) -> [CollectionNode] {
        let nodes = folders.filter { $0.parent == folder }.map(CollectionNode.folder)
            + requests.filter { $0.parent == folder }.map(CollectionNode.request)
        return nodes.sorted { $0.sortKey < $1.sortKey }
    }

    public func request(_ id: UUID) -> RequestEntry? {
        requests.first { $0.id == id }
    }

    public func folder(_ id: UUID) -> FolderEntry? {
        folders.first { $0.id == id }
    }

    public func environment(_ id: UUID) -> EnvironmentEntry? {
        environments.first { $0.id == id }
    }

    /// `folder` itself and every folder nested in it.
    public func folderAndDescendants(_ folder: UUID) -> Set<UUID> {
        var result: Set<UUID> = [folder]
        var frontier = [folder]
        while let next = frontier.popLast() {
            for child in folders where child.parent == next && result.insert(child.id).inserted {
                frontier.append(child.id)
            }
        }
        return result
    }
}

/// Owns one collection directory: loads it and serializes every write to it.
///
/// Every write compares the file on disk with the fingerprint of the version the caller edited
/// (by default the one this store last read or wrote) and refuses when they differ, then replaces it
/// atomically. That narrows, but cannot close, the window in which another program writing at the
/// same moment would have its change replaced.
public actor CollectionStore {
    public nonisolated let root: URL
    public private(set) var snapshot: CollectionSnapshot
    /// Fingerprint of each file as last read or written, keyed by relative path.
    var fingerprints: [String: Fingerprint]
    /// Where multi-file operations record their intent. `nil` for read-only users such as the CLI.
    let journalDirectory: URL?
    /// Tests only: stop a multi-file operation after this many steps, as a crash would, leaving its journal.
    var simulatedCrashAfterSteps: Int?

    public static let manifestName = "collection.json"
    static let folderManifestName = "folder.json"
    static let orderStep = 1024

    private init(root: URL, snapshot: CollectionSnapshot, fingerprints: [String: Fingerprint], journalDirectory: URL?) {
        self.root = root
        self.snapshot = snapshot
        self.fingerprints = fingerprints
        self.journalDirectory = journalDirectory
    }

    /// Opens an existing collection directory. Unreadable files are reported in `issues`; the rest loads.
    /// Pass a journal directory to allow multi-file operations and recovery.
    public static func open(at url: URL, journalDirectory: URL? = nil) async throws -> CollectionStore {
        let root = url.standardizedFileURL.resolvingSymlinksInPath()
        var loader = Loader(root: root)
        let snapshot = try loader.load()
        return CollectionStore(root: root, snapshot: snapshot, fingerprints: loader.fingerprints, journalDirectory: journalDirectory)
    }

    /// Reads a collection without opening a store: no journal, no recovery, nothing written. Returns the
    /// snapshot and the fingerprint of every file it loaded, keyed by relative path. Used by export.
    public static func readSnapshot(at url: URL) throws -> (snapshot: CollectionSnapshot, fingerprints: [String: Fingerprint]) {
        var loader = Loader(root: url.standardizedFileURL.resolvingSymlinksInPath())
        let snapshot = try loader.load()
        return (snapshot, loader.fingerprints)
    }

    /// Creates a collection at `url`, which must not exist yet. The directory appears complete or not at all.
    public static func create(at url: URL, name: String, id: UUID = UUID(), journalDirectory: URL? = nil) async throws -> CollectionStore {
        let fileManager = FileManager.default
        let target = url.standardizedFileURL
        let parent = target.deletingLastPathComponent()
        guard !fileManager.fileExists(atPath: target.path) else { throw CollectionError.alreadyExists(path: target.path) }

        let staging = parent.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tavo-staging")
        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
            let data = try CollectionFile.encode(CollectionManifest(id: id, name: name))
            try CollectionFile.write(data, to: staging.appendingPathComponent(manifestName), replacing: false)
            if renamex_np(staging.path, target.path, UInt32(RENAME_EXCL)) != 0 {
                let code = errno
                throw code == EEXIST ? CollectionError.alreadyExists(path: target.path) : POSIXError(code)
            }
        } catch {
            try? fileManager.removeItem(at: staging)
            if let error = error as? CollectionError { throw error }
            throw CollectionError.writeFailed(path: target.path, reason: error.localizedDescription)
        }
        return try await open(at: target, journalDirectory: journalDirectory)
    }

    /// Reads the directory again, after external changes. Files whose bytes still match what this store
    /// last read or wrote (including its own writes) produce identical entries.
    @discardableResult
    public func reload() throws -> CollectionSnapshot {
        var loader = Loader(root: root)
        snapshot = try loader.load()
        fingerprints = loader.fingerprints
        return snapshot
    }

    // MARK: Single-file saves

    /// Saves a request. An existing request is replaced in place; a new one is added to `folder`
    /// after its siblings. `basedOn` is the fingerprint of the version the caller edited; the save is
    /// refused if the file no longer has it. Values that look like credentials are refused unless allowed.
    @discardableResult
    public func save(
        _ document: RequestDocument,
        in folder: UUID? = nil,
        basedOn: Fingerprint? = nil,
        allowingSensitiveValues: Bool = false
    ) throws -> RequestEntry {
        if !allowingSensitiveValues {
            let names = document.http.sensitiveFieldNames
            if !names.isEmpty { throw CollectionError.containsSensitiveValues(names) }
        }
        if let index = snapshot.requests.firstIndex(where: { $0.id == document.id }) {
            var entry = snapshot.requests[index]
            var document = document
            document.order = entry.document.order
            entry.fingerprint = try replaceFile(entry.relativePath, with: try encodeForWriting(document, path: entry.relativePath),
                                                restriction: entry.restriction, basedOn: basedOn)
            entry.document = document
            snapshot.requests[index] = entry
            return entry
        }
        return try add(document, in: folder)
    }

    /// Saves `collection.json` (name and collection variables).
    @discardableResult
    public func saveManifest(_ manifest: CollectionManifest, basedOn: Fingerprint? = nil, allowingSensitiveValues: Bool = false) throws -> Fingerprint {
        if !allowingSensitiveValues {
            let names = manifest.variables.sensitiveNames(comparedTo: snapshot.manifest.variables)
            if !names.isEmpty { throw CollectionError.containsSensitiveValues(names) }
        }
        let path = Self.manifestName
        snapshot.manifestFingerprint = try replaceFile(path, with: try encodeForWriting(manifest, path: path),
                                                       restriction: snapshot.manifestRestriction, basedOn: basedOn)
        snapshot.manifest = manifest
        return snapshot.manifestFingerprint
    }

    /// Saves an environment, creating `environments/<name>.env.json` for a new one (placed last).
    @discardableResult
    public func saveEnvironment(_ document: EnvironmentDocument, basedOn: Fingerprint? = nil, allowingSensitiveValues: Bool = false) throws -> EnvironmentEntry {
        let existing = snapshot.environment(document.id)
        if !allowingSensitiveValues {
            let names = document.variables.sensitiveNames(comparedTo: existing?.document.variables ?? [])
            if !names.isEmpty { throw CollectionError.containsSensitiveValues(names) }
        }
        if var entry = existing, let index = snapshot.environments.firstIndex(where: { $0.id == document.id }) {
            var document = document
            document.order = entry.document.order
            entry.fingerprint = try replaceFile(entry.relativePath, with: try encodeForWriting(document, path: entry.relativePath),
                                                restriction: entry.restriction, basedOn: basedOn)
            entry.document = document
            snapshot.environments[index] = entry
            return entry
        }

        var document = document
        document.order = (snapshot.environments.map(\.document.order).max() ?? 0) + Self.orderStep
        let directory = root.appendingPathComponent(FileNaming.environmentsDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw CollectionError.writeFailed(path: FileNaming.environmentsDirectory, reason: error.localizedDescription)
        }
        let existingNames = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        let path = "\(FileNaming.environmentsDirectory)/\(FileNaming.environmentFileName(for: document.name, id: document.id, existing: existingNames))"
        let data = try encodeForWriting(document, path: path)
        try commit(data, to: root.appendingPathComponent(path), path: path, replacing: false)
        let entry = EnvironmentEntry(document: document, relativePath: path, restriction: nil, fingerprint: Fingerprint(data))
        snapshot.environments.append(entry)
        snapshot.environments.sort(by: Self.environmentOrder)
        return entry
    }

    /// Renames a folder (its `folder.json`; the directory name is cosmetic and kept).
    public func renameFolder(_ id: UUID, to name: String) throws {
        guard let index = snapshot.folders.firstIndex(where: { $0.id == id }) else { throw CollectionError.unknownFolder(id) }
        var entry = snapshot.folders[index]
        var manifest = entry.manifest
        manifest.name = name
        entry.fingerprint = try replaceFile(entry.relativePath, with: try encodeForWriting(manifest, path: entry.relativePath),
                                            restriction: entry.restriction, basedOn: nil)
        entry.manifest = manifest
        snapshot.folders[index] = entry
    }

    private func add(_ document: RequestDocument, in folder: UUID?) throws -> RequestEntry {
        let directoryPath = try directoryPath(of: folder)
        let directory = directoryPath.isEmpty ? root : root.appendingPathComponent(directoryPath)

        var document = document
        let lastOrder = snapshot.children(of: folder).map { $0.sortKey.0 }.max()
        document.order = lastOrder.map { $0 + Self.orderStep } ?? Self.orderStep
        let data = try encodeForWriting(document, path: directoryPath)

        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        let fileName = FileNaming.requestFileName(for: document.name, id: document.id, existing: existing)
        let path = directoryPath.isEmpty ? fileName : "\(directoryPath)/\(fileName)"
        try commit(data, to: directory.appendingPathComponent(fileName), path: path, replacing: false)

        let entry = RequestEntry(document: document, parent: folder, relativePath: path, restriction: nil, fingerprint: Fingerprint(data))
        snapshot.requests.append(entry)
        return entry
    }

    /// The directory of `folder` relative to the root ("" for the root). The folder must be writable.
    func directoryPath(of folder: UUID?) throws -> String {
        guard let folder else { return "" }
        guard let entry = snapshot.folder(folder) else { throw CollectionError.unknownFolder(folder) }
        if let restriction = entry.restriction {
            throw CollectionError.readOnly(path: entry.relativePath, reason: restriction.description)
        }
        return entry.directoryPath
    }

    /// Replaces one file after checking it still has the expected fingerprint.
    private func replaceFile(_ path: String, with data: Data, restriction: Restriction?, basedOn: Fingerprint?) throws -> Fingerprint {
        if let restriction { throw CollectionError.readOnly(path: path, reason: restriction.description) }
        let url = root.appendingPathComponent(path)
        guard let current = try? Data(contentsOf: url) else { throw CollectionError.missing(path: path) }
        guard Fingerprint(current) == (basedOn ?? fingerprints[path]) else { throw CollectionError.modifiedExternally(path: path) }
        if data != current {
            try commit(data, to: url, path: path, replacing: true)
        } else {
            fingerprints[path] = Fingerprint(data)
        }
        return Fingerprint(data)
    }

    func encodeForWriting(_ value: some Encodable, path: String) throws -> Data {
        do {
            return try CollectionFile.encode(value)
        } catch {
            throw CollectionError.writeFailed(path: path, reason: error.localizedDescription)
        }
    }

    func commit(_ data: Data, to url: URL, path: String, replacing: Bool) throws {
        do {
            try CollectionFile.write(data, to: url, replacing: replacing)
        } catch let error as POSIXError where error.code == .EEXIST {
            throw CollectionError.alreadyExists(path: path)
        } catch {
            throw CollectionError.writeFailed(path: path, reason: error.localizedDescription)
        }
        // Read back: if another writer replaced the file right after our rename, report it rather than claim success.
        guard (try? Data(contentsOf: url)) == data else {
            fingerprints[path] = nil
            throw CollectionError.modifiedExternally(path: path)
        }
        fingerprints[path] = Fingerprint(data)
    }

    static func environmentOrder(_ a: EnvironmentEntry, _ b: EnvironmentEntry) -> Bool {
        (a.document.order, a.document.name.lowercased(), a.id.uuidString) < (b.document.order, b.document.name.lowercased(), b.id.uuidString)
    }
}

/// Walks a collection directory once and builds its snapshot.
private struct Loader {
    let root: URL
    var fingerprints: [String: Fingerprint] = [:]
    var folders: [FolderEntry] = []
    var requests: [RequestEntry] = []
    var environments: [EnvironmentEntry] = []
    var issues: [CollectionIssue] = []

    init(root: URL) { self.root = root }

    mutating func load() throws -> CollectionSnapshot {
        let manifestURL = root.appendingPathComponent(CollectionStore.manifestName)
        guard let data = try? Data(contentsOf: manifestURL) else {
            throw CollectionError.notACollection(path: root.path)
        }
        let manifest: CollectionManifest
        let unknownKeys: [String]
        do throws(CollectionFile.ReadError) {
            (manifest, unknownKeys) = try CollectionFile.decode(CollectionManifest.self, from: data)
        } catch {
            switch error {
            case .newerSchema(let version): throw CollectionError.newerSchema(path: manifestURL.path, version: version)
            case .invalid(let reason): throw CollectionError.invalidFile(path: manifestURL.path, reason: reason)
            }
        }
        fingerprints[CollectionStore.manifestName] = Fingerprint(data)

        try walk(root, relativePath: "", parent: nil)
        loadEnvironments()
        markDuplicates()

        return CollectionSnapshot(
            root: root,
            manifest: manifest,
            manifestRestriction: unknownKeys.isEmpty ? nil : .unsupportedContent(unknownKeys),
            manifestFingerprint: Fingerprint(data),
            folders: folders,
            requests: requests,
            environments: environments.sorted(by: CollectionStore.environmentOrder),
            issues: issues.sorted { $0.path < $1.path }
        )
    }

    private mutating func walk(_ directory: URL, relativePath: String, parent: UUID?) throws {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        for entry in entries {
            let name = entry.lastPathComponent
            let path = relativePath.isEmpty ? name : "\(relativePath)/\(name)"
            // Hidden entries, including temp files left by an interrupted save, are not part of the collection.
            // Opening is read-only: nothing here is deleted, since a matching name doesn't prove Tavo made it.
            if name.hasPrefix(".") { continue }
            // Environments live here; a folder can't use the name.
            if relativePath.isEmpty && name.lowercased() == FileNaming.environmentsDirectory {
                if FileManager.default.fileExists(atPath: entry.appendingPathComponent(CollectionStore.folderManifestName).path) {
                    issues.append(CollectionIssue(path: path, message: "“environments” is reserved for environment files, so this folder was not loaded. Rename the directory to load it."))
                }
                continue
            }
            let values = try entry.resourceValues(forKeys: Set(keys))

            if values.isSymbolicLink == true {
                let target = entry.resolvingSymlinksInPath()
                guard target.path.hasPrefix(root.path + "/") else {
                    issues.append(CollectionIssue(path: path, message: "Symbolic link points outside the collection; it was not loaded."))
                    continue
                }
                if name.hasSuffix(FileNaming.requestSuffix), (try? target.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                    loadRequest(at: entry, path: path, parent: parent, restriction: .symbolicLink)
                } else {
                    issues.append(CollectionIssue(path: path, message: "Symbolic links to folders are not followed."))
                }
                continue
            }

            if values.isDirectory == true {
                let manifestURL = entry.appendingPathComponent(CollectionStore.folderManifestName)
                let manifestValues = try? manifestURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                guard manifestValues?.isRegularFile == true || manifestValues?.isSymbolicLink == true else { continue }
                guard manifestValues?.isSymbolicLink != true else {
                    issues.append(CollectionIssue(path: "\(path)/folder.json", message: "folder.json is a symbolic link; the folder was not loaded."))
                    continue
                }
                if let folder = loadFolder(at: manifestURL, path: "\(path)/folder.json", parent: parent) {
                    try walk(entry, relativePath: path, parent: folder)
                }
            } else if name.hasSuffix(FileNaming.requestSuffix) {
                loadRequest(at: entry, path: path, parent: parent, restriction: nil)
            }
        }
    }

    private mutating func loadEnvironments() {
        let directory = root.appendingPathComponent(FileNaming.environmentsDirectory)
        let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values?.isDirectory == true || values?.isSymbolicLink == true else { return }
        guard values?.isSymbolicLink != true else {
            issues.append(CollectionIssue(path: FileNaming.environmentsDirectory, message: "The environments folder is a symbolic link; it was not loaded."))
            return
        }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        for name in names where !name.hasPrefix(".") && name.hasSuffix(FileNaming.environmentSuffix) {
            let url = directory.appendingPathComponent(name)
            let path = "\(FileNaming.environmentsDirectory)/\(name)"
            var restriction: Restriction?
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
                guard url.resolvingSymlinksInPath().path.hasPrefix(root.path + "/") else {
                    issues.append(CollectionIssue(path: path, message: "Symbolic link points outside the collection; it was not loaded."))
                    continue
                }
                restriction = .symbolicLink
            }
            guard let (document, unknownKeys, fingerprint) = read(EnvironmentDocument.self, at: url, path: path) else { continue }
            environments.append(EnvironmentEntry(
                document: document, relativePath: path,
                restriction: unknownKeys.isEmpty ? restriction : .unsupportedContent(unknownKeys), fingerprint: fingerprint
            ))
        }
    }

    private mutating func loadFolder(at url: URL, path: String, parent: UUID?) -> UUID? {
        guard let (manifest, unknownKeys, fingerprint) = read(FolderManifest.self, at: url, path: path) else { return nil }
        folders.append(FolderEntry(
            manifest: manifest, parent: parent, relativePath: path,
            restriction: unknownKeys.isEmpty ? nil : .unsupportedContent(unknownKeys), fingerprint: fingerprint
        ))
        return manifest.id
    }

    private mutating func loadRequest(at url: URL, path: String, parent: UUID?, restriction: Restriction?) {
        guard let (document, unknownKeys, fingerprint) = read(RequestDocument.self, at: url, path: path) else { return }
        requests.append(RequestEntry(
            document: document, parent: parent, relativePath: path,
            restriction: unknownKeys.isEmpty ? restriction : .unsupportedContent(unknownKeys), fingerprint: fingerprint
        ))
    }

    private mutating func read<T: Codable>(_ type: T.Type, at url: URL, path: String) -> (T, [String], Fingerprint)? {
        guard let data = try? Data(contentsOf: url) else {
            issues.append(CollectionIssue(path: path, message: "The file could not be read."))
            return nil
        }
        do throws(CollectionFile.ReadError) {
            let result = try CollectionFile.decode(type, from: data)
            let fingerprint = Fingerprint(data)
            fingerprints[path] = fingerprint
            if !result.unknownKeys.isEmpty {
                issues.append(CollectionIssue(path: path, message: "Read-only: \(Restriction.unsupportedContent(result.unknownKeys).description)"))
            }
            return (result.value, result.unknownKeys, fingerprint)
        } catch {
            switch error {
            case .newerSchema(let version):
                issues.append(CollectionIssue(path: path, message: "Uses schema version \(version) and needs a newer version of Tavo; not loaded."))
            case .invalid(let reason):
                issues.append(CollectionIssue(path: path, message: "Not loaded: \(reason)"))
            }
        }
        return nil
    }

    /// Entries sharing an id are ambiguous targets for saving, so all of them become read-only.
    private mutating func markDuplicates() {
        func mark<Entry>(_ entries: inout [Entry], id: (Entry) -> UUID, path: (Entry) -> String, restriction: WritableKeyPath<Entry, Restriction?>) {
            let groups = Dictionary(grouping: entries.indices, by: { id(entries[$0]) })
            for indices in groups.values where indices.count > 1 {
                for i in indices {
                    entries[i][keyPath: restriction] = entries[i][keyPath: restriction] ?? .duplicateID
                    issues.append(CollectionIssue(path: path(entries[i]), message: "Read-only: \(Restriction.duplicateID.description)"))
                }
            }
        }
        mark(&requests, id: \.id, path: \.relativePath, restriction: \.restriction)
        mark(&folders, id: \.id, path: \.relativePath, restriction: \.restriction)
        mark(&environments, id: \.id, path: \.relativePath, restriction: \.restriction)
    }
}
