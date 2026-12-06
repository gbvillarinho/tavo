import Foundation

/// Tavo schema 1. A collection, folder or request export is an ordinary collection directory with the
/// same shared ids, so it opens directly and diffs cleanly in Git; file names are regenerated with the
/// store's own naming rules. Environments are canonical `.env.json` files. Secret bindings carry their id
/// and name only, as they do on disk.
enum NativeExport {
    static func write(_ source: ExportSource, _ content: ExportContent) throws -> ExportArtifact {
        guard source.scope.includesCollectionContent else {
            var taken = Set<String>()
            let files = try content.environments.map { environment in
                try Task.checkCancellation()
                let name = FileNaming.environmentFileName(for: environment.name, id: environment.id, existing: taken)
                taken.insert(name)
                return (path: name, data: try CollectionFile.encode(environment))
            }
            if files.count == 1 { return ExportArtifact(layout: .file, suggestedName: files[0].path, files: files) }
            return ExportArtifact(layout: .directory, suggestedName: ExportNaming.fileName("\(content.manifest.name) Environments"), files: files)
        }

        var files: [(path: String, data: Data)] = [(CollectionStore.manifestName, try CollectionFile.encode(content.manifest))]
        func walk(_ parent: UUID?, directory: String) throws {
            var taken = Set<String>()
            for node in source.children(of: parent) {
                try Task.checkCancellation()
                switch node {
                case .folder(let entry):
                    guard let manifest = content.folders[entry.id] else { continue }
                    let name = FileNaming.folderDirectoryName(for: manifest.name, id: entry.id, existing: taken, atRoot: parent == nil)
                    taken.insert(name)
                    let path = directory.isEmpty ? name : "\(directory)/\(name)"
                    files.append(("\(path)/\(CollectionStore.folderManifestName)", try CollectionFile.encode(manifest)))
                    try walk(entry.id, directory: path)
                case .request(let entry):
                    guard let document = content.requests[entry.id] else { continue }
                    let name = FileNaming.requestFileName(for: document.name, id: entry.id, existing: taken)
                    taken.insert(name)
                    files.append((directory.isEmpty ? name : "\(directory)/\(name)", try CollectionFile.encode(document)))
                }
            }
        }
        try walk(nil, directory: "")

        var taken = Set<String>()
        for environment in content.environments {
            let name = FileNaming.environmentFileName(for: environment.name, id: environment.id, existing: taken)
            taken.insert(name)
            files.append(("\(FileNaming.environmentsDirectory)/\(name)", try CollectionFile.encode(environment)))
        }
        return ExportArtifact(layout: .directory, suggestedName: ExportNaming.suggestedName(source, content), files: files)
    }
}

/// Names proposed for exported files and directories.
enum ExportNaming {
    /// `name` as one Finder-safe path component: no `/` or `:`, no leading dot, no control characters,
    /// at most 200 UTF-8 bytes. Falls back to "Export".
    static func fileName(_ name: String, fallback: String = "Export") -> String {
        var result = String(name.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == ":" || scalar == "\\" || scalar.properties.generalCategory == .control { return "-" }
            return Character(scalar)
        })
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasPrefix(".") { result.removeFirst() }
        while result.utf8.count > 200 { result.removeLast() }
        return result.isEmpty ? fallback : result
    }

    /// The collection name, plus the exported folder or request for a subset.
    static func suggestedName(_ source: ExportSource, _ content: ExportContent) -> String {
        let collection = content.manifest.name
        switch source.scope {
        case .collection, .environments: return fileName(collection, fallback: "Collection")
        case .folder(let id): return fileName("\(collection) - \(content.folders[id]?.name ?? "Folder")", fallback: "Collection")
        case .request(let id): return fileName("\(collection) - \(content.requests[id]?.name ?? "Request")", fallback: "Collection")
        }
    }
}
