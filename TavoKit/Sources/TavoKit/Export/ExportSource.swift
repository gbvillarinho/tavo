import Foundation

/// The saved documents one export reads, captured from disk and immutable afterwards.
///
/// Capture never opens a store, recovers a journal or writes anything. It reads the collection twice and
/// requires both reads to agree, then records a signature of everything the selection depends on (ids,
/// paths, fingerprints, skipped files in scope). `revalidate()` reads again before publication and refuses
/// if the signature changed. Stable reads detect observable changes; they cannot prove that a writer which
/// doesn't cooperate (Git, an editor) has finished a multi-file change.
public struct ExportSource: Sendable {
    public let root: URL
    public let scope: ExportScope
    public let environmentInclusion: EnvironmentInclusion
    public let manifest: CollectionManifest
    /// The selected subtree plus, for folder and request exports, its ancestors.
    public let folders: [FolderEntry]
    public let requests: [RequestEntry]
    /// In the order they will be written: collection order, or the order selected for environment exports.
    public let environments: [EnvironmentEntry]
    /// Ancestors included only so the selection keeps its place and inherited settings.
    public let contextFolders: Set<UUID>
    /// Problems in the source that block every format.
    public let findings: [ExportFinding]
    let signature: [String]

    /// Reads the collection at `url` and resolves `scope` by shared id. `journalDirectory` is where the app
    /// records multi-file operations; a pending record for this collection blocks export until the app
    /// has recovered it.
    public static func capture(
        collection url: URL, scope: ExportScope, environments: EnvironmentInclusion? = nil, journalDirectory: URL? = nil
    ) throws -> ExportSource {
        let inclusion = scope.includesCollectionContent ? (environments ?? .default(for: scope)) : .none
        let first = try select(read(url), scope: scope, inclusion: inclusion)
        let second = try select(read(url), scope: scope, inclusion: inclusion)
        guard first.signature == second.signature else {
            throw ExportError.sourceChanged("Files in the selection changed between two reads.")
        }
        var source = second
        if let journalDirectory, CollectionStore.hasInterruptedOperations(root: source.root, journalDirectory: journalDirectory) {
            source = source.adding(ExportFinding(
                code: "interrupted-operation", severity: .fatal, entity: source.collectionEntity,
                message: "An operation on this collection was interrupted and has not been recovered.",
                remedy: "Open the collection in Tavo so it can finish or undo the operation, then export again."
            ))
        }
        return source
    }

    /// Throws `sourceChanged` unless a fresh read still has exactly the captured selection.
    public func revalidate() throws {
        let fresh = try Self.select(Self.read(root), scope: scope, inclusion: environmentInclusion)
        guard fresh.signature == signature else {
            throw ExportError.sourceChanged("Something in the selection was added, removed, moved or edited.")
        }
    }

    public var collectionEntity: ExportEntity { ExportEntity(kind: .collection, id: manifest.id, name: manifest.name) }

    /// Folders and requests directly inside `folder` that this export includes, in collection order.
    public func children(of folder: UUID?) -> [CollectionNode] {
        let folderIDs = Set(folders.map(\.id)), requestIDs = Set(requests.map(\.id))
        return snapshotChildren(of: folder).filter { folderIDs.contains($0.id) || requestIDs.contains($0.id) }
    }

    /// The folders from the root down to `folder`'s parent.
    public func ancestors(of parent: UUID?) -> [FolderEntry] {
        var chain: [FolderEntry] = []
        var next = parent
        while let id = next, let folder = folders.first(where: { $0.id == id }) {
            chain.insert(folder, at: 0)
            next = folder.parent
        }
        return chain
    }

    // MARK: Selection

    private let allFolders: [FolderEntry]
    private let allRequests: [RequestEntry]

    private func snapshotChildren(of folder: UUID?) -> [CollectionNode] {
        let nodes = allFolders.filter { $0.parent == folder }.map(CollectionNode.folder)
            + allRequests.filter { $0.parent == folder }.map(CollectionNode.request)
        return nodes.sorted { $0.sortKey < $1.sortKey }
    }

    private static func read(_ url: URL) throws -> CollectionSnapshot {
        do {
            return try CollectionStore.readSnapshot(at: url).snapshot
        } catch {
            throw ExportError.unreadableSource(error.localizedDescription)
        }
    }

    private static func select(_ snapshot: CollectionSnapshot, scope: ExportScope, inclusion: EnvironmentInclusion) throws -> ExportSource {
        let collection = ExportEntity(kind: .collection, id: snapshot.manifest.id, name: snapshot.manifest.name)
        var folderIDs: Set<UUID> = []
        var requestIDs: Set<UUID> = []
        var context: Set<UUID> = []
        /// Directory prefix whose every file belongs to the selection ("" = the whole collection).
        var subtreePrefix: String?

        func ancestors(_ parent: UUID?) -> Set<UUID> {
            var result: Set<UUID> = []
            var next = parent
            while let id = next, result.insert(id).inserted { next = snapshot.folder(id)?.parent }
            return result
        }

        switch scope {
        case .collection:
            folderIDs = Set(snapshot.folders.map(\.id))
            requestIDs = Set(snapshot.requests.map(\.id))
            subtreePrefix = ""
        case .folder(let id):
            guard let folder = snapshot.folder(id) else { throw ExportError.notFound("No folder with id \(id.uuidString) in the collection.") }
            let subtree = snapshot.folderAndDescendants(id)
            context = ancestors(folder.parent)
            folderIDs = subtree.union(context)
            requestIDs = Set(snapshot.requests.filter { $0.parent.map(subtree.contains) ?? false }.map(\.id))
            subtreePrefix = folder.directoryPath + "/"
        case .request(let id):
            guard let request = snapshot.request(id) else { throw ExportError.notFound("No request with id \(id.uuidString) in the collection.") }
            context = ancestors(request.parent)
            folderIDs = context
            requestIDs = [id]
        case .environments:
            break
        }

        let environments: [EnvironmentEntry]
        switch (scope, inclusion) {
        case (.environments(let ids), _), (_, .only(let ids)):
            environments = try ids.map { id in
                guard let entry = snapshot.environment(id) else { throw ExportError.notFound("No environment with id \(id.uuidString) in the collection.") }
                return entry
            }
            guard Set(ids).count == ids.count else { throw ExportError.notFound("An environment was selected more than once.") }
        case (_, .all): environments = snapshot.environments
        case (_, .none): environments = []
        }

        // Folders and requests in snapshot order, so the signature and the output are deterministic.
        let folders = snapshot.folders.filter { folderIDs.contains($0.id) }
        let requests = snapshot.requests.filter { requestIDs.contains($0.id) }
        var findings: [ExportFinding] = []

        func check(_ restriction: Restriction?, entity: ExportEntity, path: String) {
            switch restriction {
            case .unsupportedContent(let keys)?:
                findings.append(ExportFinding(
                    code: "unsupported-content", severity: .fatal, entity: entity, field: path,
                    message: "It contains content this version of Tavo doesn't understand (\(keys.joined(separator: ", "))), which export would drop.",
                    remedy: "Update Tavo, or remove the unknown keys from \(path)."))
            case .duplicateID?:
                findings.append(ExportFinding(
                    code: "duplicate-id", severity: .fatal, entity: entity, field: path,
                    message: "Another file in the collection has the same id, so the export would be ambiguous.",
                    remedy: "Give one of the copies a new id (for example with Duplicate) and delete the other."))
            case .symbolicLink?, nil:
                break
            }
        }

        if scope.includesCollectionContent {
            check(snapshot.manifestRestriction, entity: collection, path: CollectionStore.manifestName)
        }
        for folder in folders {
            check(folder.restriction, entity: ExportEntity(kind: .folder, id: folder.id, name: folder.manifest.name), path: folder.relativePath)
        }
        for request in requests {
            check(request.restriction, entity: ExportEntity(kind: .request, id: request.id, name: request.document.name), path: request.relativePath)
        }
        for environment in environments {
            check(environment.restriction, entity: ExportEntity(kind: .environment, id: environment.id, name: environment.document.name), path: environment.relativePath)
        }

        // A file that was skipped inside the selection would silently be missing from the export.
        let environmentsPrefix = FileNaming.environmentsDirectory + "/"
        let issuesInScope = snapshot.issues.filter { issue in
            let isEnvironmentFile = issue.path.hasPrefix(environmentsPrefix) || issue.path == FileNaming.environmentsDirectory
            if isEnvironmentFile { return inclusion == .all && scope.includesCollectionContent }
            guard let subtreePrefix else { return false }
            return subtreePrefix.isEmpty || issue.path.hasPrefix(subtreePrefix)
        }
        for issue in issuesInScope {
            findings.append(ExportFinding(
                code: "unreadable-file", severity: .fatal, entity: collection, field: issue.path,
                message: "A file in the selection was not loaded: \(issue.message)",
                remedy: "Fix or remove \(issue.path), or export a smaller selection."))
        }

        var signature = ["manifest:\(snapshot.manifestFingerprint.digest)"]
        signature += folders.map { "folder:\($0.id):\($0.parent?.uuidString ?? "-"):\($0.relativePath):\($0.fingerprint.digest)" }
        signature += requests.map { "request:\($0.id):\($0.parent?.uuidString ?? "-"):\($0.relativePath):\($0.fingerprint.digest)" }
        signature += environments.map { "environment:\($0.id):\($0.relativePath):\($0.fingerprint.digest)" }
        signature += issuesInScope.map { "issue:\($0.path):\($0.message)" }

        return ExportSource(
            root: snapshot.root, scope: scope, environmentInclusion: inclusion, manifest: snapshot.manifest,
            folders: folders, requests: requests, environments: environments, contextFolders: context,
            findings: findings, signature: signature, allFolders: snapshot.folders, allRequests: snapshot.requests
        )
    }

    private func adding(_ finding: ExportFinding) -> ExportSource {
        ExportSource(root: root, scope: scope, environmentInclusion: environmentInclusion, manifest: manifest, folders: folders,
                     requests: requests, environments: environments, contextFolders: contextFolders, findings: findings + [finding],
                     signature: signature, allFolders: allFolders, allRequests: allRequests)
    }

    private init(root: URL, scope: ExportScope, environmentInclusion: EnvironmentInclusion, manifest: CollectionManifest, folders: [FolderEntry],
                 requests: [RequestEntry], environments: [EnvironmentEntry], contextFolders: Set<UUID>, findings: [ExportFinding],
                 signature: [String], allFolders: [FolderEntry], allRequests: [RequestEntry]) {
        self.root = root
        self.scope = scope
        self.environmentInclusion = environmentInclusion
        self.manifest = manifest
        self.folders = folders
        self.requests = requests
        self.environments = environments
        self.contextFolders = contextFolders
        self.findings = findings
        self.signature = signature
        self.allFolders = allFolders
        self.allRequests = allRequests
    }
}
