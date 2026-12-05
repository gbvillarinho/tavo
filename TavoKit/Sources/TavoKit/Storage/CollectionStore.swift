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
}

public struct FolderEntry: Hashable, Sendable, Identifiable {
    public var manifest: FolderManifest
    public var parent: UUID?
    public var relativePath: String
    public var restriction: Restriction?
    public var id: UUID { manifest.id }
}

public struct RequestEntry: Hashable, Sendable, Identifiable {
    public var document: RequestDocument
    public var parent: UUID?
    public var relativePath: String
    public var restriction: Restriction?
    public var id: UUID { document.id }

    /// Sending ignores nothing: content this version doesn't understand blocks execution.
    public var canSend: Bool {
        if case .unsupportedContent = restriction { return false }
        return true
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
    public var folders: [FolderEntry]
    public var requests: [RequestEntry]
    /// Files that were skipped or are restricted, with the reason.
    public var issues: [CollectionIssue]

    /// Folders and requests directly inside `folder` (`nil` for the root), in display order.
    public func children(of folder: UUID?) -> [CollectionNode] {
        let nodes = folders.filter { $0.parent == folder }.map(CollectionNode.folder)
            + requests.filter { $0.parent == folder }.map(CollectionNode.request)
        return nodes.sorted { $0.sortKey < $1.sortKey }
    }

    public func request(_ id: UUID) -> RequestEntry? {
        requests.first { $0.id == id }
    }
}

/// Owns one collection directory: loads it and serializes every write to it.
///
/// Saves compare the file with the bytes last read or written and refuse when they differ, then
/// replace it atomically. That narrows, but cannot close, the window in which another program
/// writing at the same moment would have its change replaced.
public actor CollectionStore {
    public nonisolated let root: URL
    public private(set) var snapshot: CollectionSnapshot
    /// Bytes of each file as last read or written, keyed by relative path, to detect external edits.
    private var knownContents: [String: Data]

    private static let manifestName = "collection.json"
    private static let folderManifestName = "folder.json"
    static let orderStep = 1024

    private init(root: URL, snapshot: CollectionSnapshot, knownContents: [String: Data]) {
        self.root = root
        self.snapshot = snapshot
        self.knownContents = knownContents
    }

    /// Opens an existing collection directory. Unreadable files are reported in `issues`; the rest loads.
    public static func open(at url: URL) async throws -> CollectionStore {
        let root = url.standardizedFileURL.resolvingSymlinksInPath()
        var loader = Loader(root: root)
        let snapshot = try loader.load()
        return CollectionStore(root: root, snapshot: snapshot, knownContents: loader.contents)
    }

    /// Creates a collection at `url`, which must not exist yet. The directory appears complete or not at all.
    public static func create(at url: URL, name: String, id: UUID = UUID()) async throws -> CollectionStore {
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
        return try await open(at: target)
    }

    /// Saves a request. An existing request is replaced in place; a new one is added to `folder`
    /// after its siblings. Values that look like credentials are refused unless explicitly allowed.
    @discardableResult
    public func save(
        _ document: RequestDocument,
        in folder: UUID? = nil,
        allowingSensitiveValues: Bool = false
    ) throws -> RequestEntry {
        if !allowingSensitiveValues {
            let names = document.http.sensitiveFieldNames
            if !names.isEmpty { throw CollectionError.containsSensitiveValues(names) }
        }
        if let index = snapshot.requests.firstIndex(where: { $0.id == document.id }) {
            return try replace(at: index, with: document)
        }
        return try add(document, in: folder)
    }

    private func replace(at index: Int, with document: RequestDocument) throws -> RequestEntry {
        var entry = snapshot.requests[index]
        let path = entry.relativePath
        if let restriction = entry.restriction { throw CollectionError.readOnly(path: path, reason: restriction.description) }

        let url = root.appendingPathComponent(path)
        guard let current = try? Data(contentsOf: url) else { throw CollectionError.missing(path: path) }
        guard current == knownContents[path] else { throw CollectionError.modifiedExternally(path: path) }

        var document = document
        document.order = entry.document.order
        let data = try encodeForWriting(document, path: path)
        if data != current {
            try commit(data, to: url, path: path, replacing: true)
        }
        entry.document = document
        snapshot.requests[index] = entry
        return entry
    }

    private func add(_ document: RequestDocument, in folder: UUID?) throws -> RequestEntry {
        var directoryPath = ""
        if let folder {
            guard let entry = snapshot.folders.first(where: { $0.id == folder }) else { throw CollectionError.unknownFolder(folder) }
            if let restriction = entry.restriction {
                throw CollectionError.readOnly(path: entry.relativePath, reason: restriction.description)
            }
            directoryPath = (entry.relativePath as NSString).deletingLastPathComponent
        }
        let directory = directoryPath.isEmpty ? root : root.appendingPathComponent(directoryPath)

        var document = document
        let lastOrder = snapshot.children(of: folder).map { $0.sortKey.0 }.max()
        document.order = lastOrder.map { $0 + Self.orderStep } ?? Self.orderStep
        let data = try encodeForWriting(document, path: directoryPath)

        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        let fileName = FileNaming.requestFileName(for: document.name, id: document.id, existing: existing)
        let path = directoryPath.isEmpty ? fileName : "\(directoryPath)/\(fileName)"
        try commit(data, to: directory.appendingPathComponent(fileName), path: path, replacing: false)

        let entry = RequestEntry(document: document, parent: folder, relativePath: path, restriction: nil)
        snapshot.requests.append(entry)
        return entry
    }

    private func encodeForWriting(_ document: RequestDocument, path: String) throws -> Data {
        do {
            return try CollectionFile.encode(document)
        } catch {
            throw CollectionError.writeFailed(path: path, reason: error.localizedDescription)
        }
    }

    private func commit(_ data: Data, to url: URL, path: String, replacing: Bool) throws {
        do {
            try CollectionFile.write(data, to: url, replacing: replacing)
        } catch let error as POSIXError where error.code == .EEXIST {
            throw CollectionError.alreadyExists(path: path)
        } catch {
            throw CollectionError.writeFailed(path: path, reason: error.localizedDescription)
        }
        // Read back: if another writer replaced the file right after our rename, report it rather than claim success.
        guard (try? Data(contentsOf: url)) == data else {
            knownContents[path] = nil
            throw CollectionError.modifiedExternally(path: path)
        }
        knownContents[path] = data
    }
}

/// Walks a collection directory once and builds its snapshot.
private struct Loader {
    let root: URL
    var contents: [String: Data] = [:]
    var folders: [FolderEntry] = []
    var requests: [RequestEntry] = []
    var issues: [CollectionIssue] = []

    init(root: URL) { self.root = root }

    mutating func load() throws -> CollectionSnapshot {
        let manifestURL = root.appendingPathComponent("collection.json")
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
        contents["collection.json"] = data

        try walk(root, relativePath: "", parent: nil)
        markDuplicates()

        return CollectionSnapshot(
            root: root,
            manifest: manifest,
            manifestRestriction: unknownKeys.isEmpty ? nil : .unsupportedContent(unknownKeys),
            folders: folders,
            requests: requests,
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
                let manifestURL = entry.appendingPathComponent("folder.json")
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

    private mutating func loadFolder(at url: URL, path: String, parent: UUID?) -> UUID? {
        guard let (manifest, unknownKeys) = read(FolderManifest.self, at: url, path: path) else { return nil }
        folders.append(FolderEntry(
            manifest: manifest, parent: parent, relativePath: path,
            restriction: unknownKeys.isEmpty ? nil : .unsupportedContent(unknownKeys)
        ))
        return manifest.id
    }

    private mutating func loadRequest(at url: URL, path: String, parent: UUID?, restriction: Restriction?) {
        guard let (document, unknownKeys) = read(RequestDocument.self, at: url, path: path) else { return }
        requests.append(RequestEntry(
            document: document, parent: parent, relativePath: path,
            restriction: unknownKeys.isEmpty ? restriction : .unsupportedContent(unknownKeys)
        ))
    }

    private mutating func read<T: Codable>(_ type: T.Type, at url: URL, path: String) -> (T, [String])? {
        guard let data = try? Data(contentsOf: url) else {
            issues.append(CollectionIssue(path: path, message: "The file could not be read."))
            return nil
        }
        do throws(CollectionFile.ReadError) {
            let result = try CollectionFile.decode(type, from: data)
            contents[path] = data
            if !result.unknownKeys.isEmpty {
                issues.append(CollectionIssue(path: path, message: "Read-only: \(Restriction.unsupportedContent(result.unknownKeys).description)"))
            }
            return (result.value, result.unknownKeys)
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
        let requestCounts = Dictionary(grouping: requests.indices, by: { requests[$0].id })
        for indices in requestCounts.values where indices.count > 1 {
            for i in indices {
                requests[i].restriction = requests[i].restriction ?? .duplicateID
                issues.append(CollectionIssue(path: requests[i].relativePath, message: "Read-only: \(Restriction.duplicateID.description)"))
            }
        }
        let folderCounts = Dictionary(grouping: folders.indices, by: { folders[$0].id })
        for indices in folderCounts.values where indices.count > 1 {
            for i in indices {
                folders[i].restriction = folders[i].restriction ?? .duplicateID
                issues.append(CollectionIssue(path: folders[i].relativePath, message: "Read-only: \(Restriction.duplicateID.description)"))
            }
        }
    }
}
