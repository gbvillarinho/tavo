import Foundation

/// What to do when an imported collection variable has the name of one the destination already has.
public enum ImportVariableConflicts: String, Sendable, CaseIterable {
    case keepExisting
    case useImported
}

/// Something in the destination the import collides with, and what will happen.
public struct ImportConflict: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable { case variable, environment, folder, collection }
    public var kind: Kind
    public var name: String
    public var message: String
    public var id: String { "\(kind)|\(name)" }
}

/// An import made ready for one destination: final ids and names, merged variables and conflicts. Building
/// one writes nothing; `CollectionStore.createImported` or `commitImport` writes it.
public struct PreparedImport: Sendable {
    public let content: ImportedCollection
    /// Values for secret bindings by their final id, for the Keychain. Never written to files.
    public let secretValues: [UUID: String]
    public let conflicts: [ImportConflict]
    /// The collection's variables after the import, for an existing collection; `nil` if unchanged.
    let manifestVariables: [VariableBinding]?
    let parent: UUID?
}

extension ImportPlan {
    /// The import as a new collection named `name`. A Tavo collection keeps its ids.
    public func prepareNewCollection(named name: String) -> PreparedImport {
        var content = content
        content.manifest.name = name
        return PreparedImport(content: content, secretValues: secretValues, conflicts: [], manifestVariables: nil, parent: nil)
    }

    /// The import added to an existing collection, inside `parent` (`nil` for the top level). Folders and
    /// requests go into one new folder named after the import (a single request is added as is),
    /// environments are added with distinct names, and collection variables are merged by name as chosen.
    /// Everything gets new ids, so nothing can collide with what the collection already has.
    public func prepare(into snapshot: CollectionSnapshot, parent: UUID?, variables policy: ImportVariableConflicts) -> PreparedImport {
        var bindingIDs: [UUID: UUID] = [:]
        func renew(_ bindings: [VariableBinding]) -> [VariableBinding] {
            bindings.map { binding in
                var binding = binding
                let id = UUID()
                bindingIDs[binding.id] = id
                binding.id = id
                return binding
            }
        }
        func renew(_ nodes: [ImportedNode]) -> [ImportedNode] {
            nodes.map { node in
                switch node {
                case .folder(var manifest, let children):
                    manifest.id = UUID()
                    return .folder(manifest, renew(children))
                case .request(var document):
                    document.id = UUID()
                    return .request(document)
                }
            }
        }
        var conflicts: [ImportConflict] = []

        // Collection variables, merged by name.
        var merged = snapshot.manifest.variables
        for binding in renew(content.manifest.variables) {
            guard let index = merged.firstIndex(where: { $0.name == binding.name }) else {
                merged.append(binding)
                continue
            }
            let existing = merged[index]
            let importedSecret = secretValues[bindingIDs.first { $0.value == binding.id }?.key ?? binding.id]
            if existing.value == binding.value && (importedSecret == nil || !binding.isSecret) { continue }
            switch policy {
            case .keepExisting:
                conflicts.append(ImportConflict(kind: .variable, name: binding.name, message: "The collection already has “\(binding.name)”; its value is kept."))
                bindingIDs = bindingIDs.filter { $0.value != binding.id }
            case .useImported:
                conflicts.append(ImportConflict(kind: .variable, name: binding.name, message: "The collection already has “\(binding.name)”; the imported value replaces it."))
                merged[index].value = binding.value
                merged[index].enabled = binding.enabled
                if !binding.description.isEmpty { merged[index].description = binding.description }
                if let old = bindingIDs.first(where: { $0.value == binding.id })?.key { bindingIDs[old] = existing.id }
            }
        }

        var takenEnvironments = Set(snapshot.environments.map { $0.document.name.lowercased() })
        var environments: [EnvironmentDocument] = []
        for var environment in content.environments {
            environment.id = UUID()
            environment.variables = renew(environment.variables)
            let original = environment.name
            var suffix = 2
            while takenEnvironments.contains(environment.name.lowercased()) {
                environment.name = "\(original) \(suffix)"
                suffix += 1
            }
            if environment.name != original {
                conflicts.append(ImportConflict(kind: .environment, name: original, message: "An environment named “\(original)” exists; the imported one is added as “\(environment.name)”."))
            }
            takenEnvironments.insert(environment.name.lowercased())
            environments.append(environment)
        }

        var nodes = renew(content.nodes)
        let isSingleRequest = nodes.count == 1 && { if case .request = nodes[0] { true } else { false } }()
        if !nodes.isEmpty && !isSingleRequest {
            let siblings = Set(snapshot.children(of: parent).map { node -> String in
                switch node {
                case .folder(let folder): folder.manifest.name.lowercased()
                case .request(let request): request.document.name.lowercased()
                }
            })
            var name = content.manifest.name, suffix = 2
            while siblings.contains(name.lowercased()) {
                name = "\(content.manifest.name) \(suffix)"
                suffix += 1
            }
            if name != content.manifest.name {
                conflicts.append(ImportConflict(kind: .folder, name: content.manifest.name, message: "“\(content.manifest.name)” already exists here; the import is added as “\(name)”."))
            }
            nodes = [.folder(FolderManifest(name: name, auth: .inherit, description: content.manifest.description), nodes)]
        }

        var values: [UUID: String] = [:]
        for (old, value) in secretValues {
            if let id = bindingIDs[old] { values[id] = value }
        }
        var result = content
        result.manifest = snapshot.manifest
        result.manifest.variables = merged
        result.nodes = nodes
        result.environments = environments
        return PreparedImport(content: result, secretValues: values, conflicts: conflicts,
                              manifestVariables: merged == snapshot.manifest.variables ? nil : merged, parent: parent)
    }
}

extension CollectionStore {
    /// Writes a prepared import as a new collection at `url`, which must not exist. The directory is built
    /// in a hidden sibling and appears complete with one rename, or not at all.
    public static func createImported(_ prepared: PreparedImport, at url: URL) throws -> URL {
        var files: [String: Data] = [manifestName: try CollectionFile.encode(prepared.content.manifest)]
        do {
            try layout(prepared.content.nodes, in: "", atRoot: true, into: &files)
            var taken = Set<String>()
            for environment in prepared.content.environments {
                let name = FileNaming.environmentFileName(for: environment.name, id: environment.id, existing: taken)
                taken.insert(name)
                files["\(FileNaming.environmentsDirectory)/\(name)"] = try CollectionFile.encode(environment)
            }
            return try publishNewDirectory(at: url, files: files)
        } catch is CancellationError {
            throw ImportError.cancelled
        }
    }

    /// Adds a prepared import to this collection as one journaled operation: the new folder (or request)
    /// and environment files appear together or not at all. Changed collection variables are saved first
    /// and restored if the rest fails. Returns the id of the folder or request added, if any.
    @discardableResult
    public func commitImport(_ prepared: PreparedImport) throws -> UUID? {
        guard !Task.isCancelled else { throw ImportError.cancelled }
        let parentPath = try directoryPath(of: prepared.parent)
        var steps: [JournalRecord.Step] = []
        var payloads: [Int: StepPayload] = [:]
        var added: UUID?
        let order = nextOrder(in: prepared.parent)
        switch prepared.content.nodes.first {
        case .folder(var manifest, let children)?:
            manifest.order = order
            var tree: [String: Data] = [Self.folderManifestName: try encodeForWriting(manifest, path: manifest.name)]
            try Self.layout(children, in: "", atRoot: false, into: &tree)
            let directory = newDirectoryPath(for: manifest.name, id: manifest.id, in: parentPath)
            payloads[steps.count] = .tree(tree)
            steps.append(.createDirectory(staging: stagingPath(for: directory), final: directory))
            added = manifest.id
        case .request(var document)?:
            document.order = order
            let directory = parentPath.isEmpty ? root : root.appendingPathComponent(parentPath)
            let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            let name = FileNaming.requestFileName(for: document.name, id: document.id, existing: existing)
            let path = parentPath.isEmpty ? name : "\(parentPath)/\(name)"
            let data = try encodeForWriting(document, path: path)
            payloads[steps.count] = .file(data)
            steps.append(.add(path: path, after: Fingerprint(data)))
            added = document.id
        case nil:
            break
        }
        if !prepared.content.environments.isEmpty {
            let directory = root.appendingPathComponent(FileNaming.environmentsDirectory)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                throw CollectionError.writeFailed(path: FileNaming.environmentsDirectory, reason: error.localizedDescription)
            }
            var taken = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            var environmentOrder = snapshot.environments.map(\.document.order).max() ?? 0
            for var environment in prepared.content.environments {
                environmentOrder += Self.orderStep
                environment.order = environmentOrder
                let name = FileNaming.environmentFileName(for: environment.name, id: environment.id, existing: taken)
                taken.insert(name)
                let path = "\(FileNaming.environmentsDirectory)/\(name)"
                let data = try encodeForWriting(environment, path: path)
                payloads[steps.count] = .file(data)
                steps.append(.add(path: path, after: Fingerprint(data)))
            }
        }

        let original = snapshot.manifest
        var savedManifest: Fingerprint?
        if let variables = prepared.manifestVariables {
            var manifest = original
            manifest.variables = variables
            savedManifest = try saveManifest(manifest, allowingSensitiveValues: true)
        }
        do {
            try Task.checkCancellation()
            if !steps.isEmpty { try perform(steps, payloads: payloads) }
        } catch {
            if let savedManifest { _ = try? saveManifest(original, basedOn: savedManifest, allowingSensitiveValues: true) }
            if error is CancellationError { throw ImportError.cancelled }
            throw error
        }
        try reload()
        return added
    }

    /// Folder directories and request files for `nodes`, by relative path, named by the store's rules.
    static func layout(_ nodes: [ImportedNode], in directory: String, atRoot: Bool, into files: inout [String: Data]) throws {
        var taken = Set<String>()
        for node in nodes {
            try Task.checkCancellation()
            switch node {
            case .folder(let manifest, let children):
                let name = FileNaming.folderDirectoryName(for: manifest.name, id: manifest.id, existing: taken, atRoot: atRoot)
                taken.insert(name)
                let path = directory.isEmpty ? name : "\(directory)/\(name)"
                files["\(path)/\(folderManifestName)"] = try CollectionFile.encode(manifest)
                try layout(children, in: path, atRoot: false, into: &files)
            case .request(let document):
                let name = FileNaming.requestFileName(for: document.name, id: document.id, existing: taken)
                taken.insert(name)
                files[directory.isEmpty ? name : "\(directory)/\(name)"] = try CollectionFile.encode(document)
            }
        }
    }

    /// Builds `files` in a hidden staging sibling of `url` and renames it into place exclusively. Anything
    /// already at `url` is never replaced; on error or cancellation only the stage is removed.
    static func publishNewDirectory(at url: URL, files: [String: Data]) throws -> URL {
        let fileManager = FileManager.default
        let target = url.standardizedFileURL
        let parent = target.deletingLastPathComponent()
        guard !fileManager.fileExists(atPath: target.path) else { throw CollectionError.alreadyExists(path: target.path) }
        let staging = parent.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tavo-staging")
        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
            for (path, data) in files.sorted(by: { $0.key < $1.key }) {
                try Task.checkCancellation()
                let file = staging.appendingPathComponent(path)
                try fileManager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try CollectionFile.write(data, to: file, replacing: false)
            }
            try Task.checkCancellation()
            if renamex_np(staging.path, target.path, UInt32(RENAME_EXCL)) != 0 {
                let code = errno
                throw code == EEXIST ? CollectionError.alreadyExists(path: target.path) : POSIXError(code)
            }
        } catch {
            try? fileManager.removeItem(at: staging)
            if error is CancellationError || error is CollectionError { throw error }
            throw CollectionError.writeFailed(path: target.path, reason: error.localizedDescription)
        }
        return target
    }
}
