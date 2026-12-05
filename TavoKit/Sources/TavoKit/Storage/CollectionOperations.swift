import Foundation

/// Structural operations: folders, duplicates, moves, reordering and deletion. Operations touching more
/// than one file run through the journal; deletion moves items to the Trash, where they can be recovered.
extension CollectionStore {
    /// Creates an empty folder at the end of `parent`. The directory appears complete or not at all.
    @discardableResult
    public func createFolder(named name: String, in parent: UUID?) throws -> FolderEntry {
        let parentPath = try directoryPath(of: parent)
        let id = UUID()
        let manifest = FolderManifest(id: id, name: name, order: nextOrder(in: parent))
        let directory = newDirectoryPath(for: name, id: id, in: parentPath)
        try perform([.createDirectory(staging: stagingPath(for: directory), final: directory)],
                    payloads: [0: .tree([Self.folderManifestName: try encodeForWriting(manifest, path: directory)])])
        try reload()
        guard let entry = snapshot.folder(id) else { throw CollectionError.unknownFolder(id) }
        return entry
    }

    /// Copies a request, with a new id, right after the original.
    @discardableResult
    public func duplicateRequest(_ id: UUID) throws -> RequestEntry {
        guard let original = snapshot.request(id) else { throw CollectionError.unknownItem(id) }
        if case .unsupportedContent = original.restriction {
            throw CollectionError.readOnly(path: original.relativePath, reason: original.restriction!.description)
        }
        var copy = original.document
        copy.id = UUID()
        copy.name += " copy"

        var steps: [JournalRecord.Step] = []
        var payloads: [Int: StepPayload] = [:]
        copy.order = try placeAfter(id, in: original.parent, steps: &steps, payloads: &payloads)
        let directory = try directoryPath(of: original.parent)
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(directory).path)) ?? [])
        let fileName = FileNaming.requestFileName(for: copy.name, id: copy.id, existing: existing)
        let path = directory.isEmpty ? fileName : "\(directory)/\(fileName)"
        let data = try encodeForWriting(copy, path: path)
        payloads[steps.count] = .file(data)
        steps.append(.add(path: path, after: Fingerprint(data)))
        try perform(steps, payloads: payloads)
        try reload()
        guard let entry = snapshot.request(copy.id) else { throw CollectionError.unknownItem(copy.id) }
        return entry
    }

    /// Copies a folder and everything in it, with new ids, right after the original.
    @discardableResult
    public func duplicateFolder(_ id: UUID) throws -> FolderEntry {
        guard let original = snapshot.folder(id) else { throw CollectionError.unknownFolder(id) }
        let nested = snapshot.folderAndDescendants(id)
        let folders = snapshot.folders.filter { nested.contains($0.id) }
        let requests = snapshot.requests.filter { $0.parent.map(nested.contains) ?? false }
        let blocked = folders.compactMap { f in f.restriction.map { (f.relativePath, $0) } }
            + requests.compactMap { r in r.restriction.map { (r.relativePath, $0) } }
        if let (path, restriction) = blocked.first(where: { if case .unsupportedContent = $0.1 { true } else { false } }) {
            throw CollectionError.readOnly(path: path, reason: restriction.description)
        }

        let sourceDirectory = original.directoryPath
        func relative(_ path: String) -> String { String(path.dropFirst(sourceDirectory.count + 1)) }
        var tree: [String: Data] = [:]
        var copyID = UUID()
        for folder in folders {
            var manifest = folder.manifest
            manifest.id = UUID()
            if folder.id == id {
                copyID = manifest.id
                manifest.name += " copy"
            }
            tree[relative(folder.relativePath)] = try encodeForWriting(manifest, path: folder.relativePath)
        }
        for request in requests {
            var document = request.document
            document.id = UUID()
            tree[relative(request.relativePath)] = try encodeForWriting(document, path: request.relativePath)
        }

        var steps: [JournalRecord.Step] = []
        var payloads: [Int: StepPayload] = [:]
        let order = try placeAfter(id, in: original.parent, steps: &steps, payloads: &payloads)
        var manifest = try JSONDecoder().decode(FolderManifest.self, from: tree[Self.folderManifestName]!)
        manifest.order = order
        tree[Self.folderManifestName] = try encodeForWriting(manifest, path: original.relativePath)

        let parentPath = (sourceDirectory as NSString).deletingLastPathComponent
        let directory = newDirectoryPath(for: manifest.name, id: copyID, in: parentPath)
        payloads[steps.count] = .tree(tree)
        steps.append(.createDirectory(staging: stagingPath(for: directory), final: directory))
        try perform(steps, payloads: payloads)
        try reload()
        guard let entry = snapshot.folder(copyID) else { throw CollectionError.unknownFolder(copyID) }
        return entry
    }

    /// Moves a request or folder to position `index` among the children of `parent` (`nil` for the root).
    /// `index` counts the destination's children without the item being moved.
    public func move(_ id: UUID, to parent: UUID?, at index: Int) throws {
        let node: CollectionNode
        if let request = snapshot.request(id) {
            node = .request(request)
        } else if let folder = snapshot.folder(id) {
            node = .folder(folder)
            if let parent, snapshot.folderAndDescendants(id).contains(parent) {
                throw CollectionError.invalidMove("A folder can't be moved into itself.")
            }
        } else {
            throw CollectionError.unknownItem(id)
        }
        let (path, currentParent, restriction, fingerprint, kind, currentOrder): (String, UUID?, Restriction?, Fingerprint, JournalRecord.Kind, Int) = switch node {
        case .request(let r): (r.relativePath, r.parent, r.restriction, r.fingerprint, .request, r.document.order)
        case .folder(let f): (f.relativePath, f.parent, f.restriction, f.fingerprint, .folder, f.manifest.order)
        }
        if let restriction { throw CollectionError.readOnly(path: path, reason: restriction.description) }
        let targetDirectory = try directoryPath(of: parent)

        var steps: [JournalRecord.Step] = []
        var payloads: [Int: StepPayload] = [:]
        let siblings = snapshot.children(of: parent).filter { $0.id != id }
        let order = try place(at: index, among: siblings, steps: &steps, payloads: &payloads)

        var manifestPath = path
        if parent != currentParent {
            // A request moves as its file; a folder as its directory, checked through its folder.json.
            let (from, checked, name): (String, String, String) = switch node {
            case .request(let r):
                (r.relativePath, "", FileNaming.requestFileName(
                    for: r.document.name, id: r.id,
                    existing: Set((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(targetDirectory).path)) ?? [])))
            case .folder(let f):
                (f.directoryPath, Self.folderManifestName, (newDirectoryPath(for: f.manifest.name, id: f.id, in: targetDirectory) as NSString).lastPathComponent)
            }
            let to = targetDirectory.isEmpty ? name : "\(targetDirectory)/\(name)"
            steps.append(.rename(from: from, to: to, checked: checked, expected: fingerprint))
            manifestPath = checked.isEmpty ? to : "\(to)/\(checked)"
        }
        if order != currentOrder {
            let data = try Self.settingOrder(order, kind: kind, in: try currentBytes(path, expected: fingerprint))
            payloads[steps.count] = .file(data)
            steps.append(.reorder(path: manifestPath, kind: kind, from: currentOrder, before: fingerprint, after: Fingerprint(data)))
        }
        guard !steps.isEmpty else { return }
        try perform(steps, payloads: payloads)
        try reload()
    }

    /// Moves an environment to position `index` in the environment list.
    public func moveEnvironment(_ id: UUID, to index: Int) throws {
        guard let entry = snapshot.environment(id) else { throw CollectionError.unknownItem(id) }
        if let restriction = entry.restriction { throw CollectionError.readOnly(path: entry.relativePath, reason: restriction.description) }
        let others = snapshot.environments.filter { $0.id != id }
        var steps: [JournalRecord.Step] = []
        var payloads: [Int: StepPayload] = [:]
        let placement = Self.placement(at: index, among: others.map(\.document.order))
        for (position, order) in placement.renumbered {
            try appendReorder(others[position].relativePath, kind: .environment, from: others[position].document.order,
                              to: order, fingerprint: others[position].fingerprint, restriction: others[position].restriction,
                              steps: &steps, payloads: &payloads)
        }
        try appendReorder(entry.relativePath, kind: .environment, from: entry.document.order, to: placement.order,
                          fingerprint: entry.fingerprint, restriction: nil, steps: &steps, payloads: &payloads)
        guard !steps.isEmpty else { return }
        try perform(steps, payloads: payloads)
        try reload()
    }

    /// Moves a request or folder to the Trash, unless its file changed outside Tavo.
    /// Returns where it went in the Trash.
    @discardableResult
    public func trash(_ id: UUID) throws -> URL? {
        let (url, checked, fingerprint): (URL, String, Fingerprint)
        if let request = snapshot.request(id) {
            (url, checked, fingerprint) = (root.appendingPathComponent(request.relativePath), request.relativePath, request.fingerprint)
        } else if let folder = snapshot.folder(id) {
            (url, checked, fingerprint) = (root.appendingPathComponent(folder.directoryPath), folder.relativePath, folder.fingerprint)
        } else {
            throw CollectionError.unknownItem(id)
        }
        return try moveToTrash(url, checked: checked, expected: fingerprint)
    }

    /// Moves an environment file to the Trash. Its Keychain values are kept, so restoring the file
    /// from the Trash restores the environment completely.
    @discardableResult
    public func trashEnvironment(_ id: UUID, basedOn: Fingerprint? = nil) throws -> URL? {
        guard let entry = snapshot.environment(id) else { throw CollectionError.unknownItem(id) }
        return try moveToTrash(root.appendingPathComponent(entry.relativePath), checked: entry.relativePath, expected: basedOn ?? entry.fingerprint)
    }

    private func moveToTrash(_ url: URL, checked: String, expected: Fingerprint) throws -> URL? {
        guard let current = Fingerprint.ofFile(at: root.appendingPathComponent(checked)) else { throw CollectionError.missing(path: checked) }
        guard current == expected else { throw CollectionError.modifiedExternally(path: checked) }
        var trashed: NSURL?
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
        } catch {
            throw CollectionError.writeFailed(path: checked, reason: error.localizedDescription)
        }
        try reload()
        return trashed as URL?
    }

    // MARK: Placement

    /// The `order` for an item inserted at `index` among siblings with ascending `orders`, and the
    /// siblings (by position) that must be renumbered first because no gap is left.
    static func placement(at index: Int, among orders: [Int]) -> (order: Int, renumbered: [Int: Int]) {
        let index = max(0, min(index, orders.count))
        let previous = index > 0 ? orders[index - 1] : nil
        let next = index < orders.count ? orders[index] : nil
        switch (previous, next) {
        case (nil, nil): return (orderStep, [:])
        case (let previous?, nil): return (previous + orderStep, [:])
        case (nil, let next?): return (next - orderStep, [:])
        case (let previous?, let next?) where next - previous >= 2: return (previous + (next - previous) / 2, [:])
        default:
            var renumbered: [Int: Int] = [:]
            for (position, order) in orders.enumerated() {
                let new = (position < index ? position + 1 : position + 2) * orderStep
                if new != order { renumbered[position] = new }
            }
            return ((index + 1) * orderStep, renumbered)
        }
    }

    private func place(at index: Int, among siblings: [CollectionNode], steps: inout [JournalRecord.Step], payloads: inout [Int: StepPayload]) throws -> Int {
        let placement = Self.placement(at: index, among: siblings.map { $0.sortKey.0 })
        for (position, order) in placement.renumbered.sorted(by: { $0.key < $1.key }) {
            switch siblings[position] {
            case .request(let r):
                try appendReorder(r.relativePath, kind: .request, from: r.document.order, to: order, fingerprint: r.fingerprint,
                                  restriction: r.restriction, steps: &steps, payloads: &payloads)
            case .folder(let f):
                try appendReorder(f.relativePath, kind: .folder, from: f.manifest.order, to: order, fingerprint: f.fingerprint,
                                  restriction: f.restriction, steps: &steps, payloads: &payloads)
            }
        }
        return placement.order
    }

    private func placeAfter(_ id: UUID, in parent: UUID?, steps: inout [JournalRecord.Step], payloads: inout [Int: StepPayload]) throws -> Int {
        let siblings = snapshot.children(of: parent)
        let index = (siblings.firstIndex { $0.id == id } ?? siblings.count - 1) + 1
        return try place(at: index, among: siblings, steps: &steps, payloads: &payloads)
    }

    private func appendReorder(
        _ path: String, kind: JournalRecord.Kind, from: Int, to: Int, fingerprint: Fingerprint, restriction: Restriction?,
        steps: inout [JournalRecord.Step], payloads: inout [Int: StepPayload]
    ) throws {
        guard from != to else { return }
        if let restriction { throw CollectionError.readOnly(path: path, reason: restriction.description) }
        let data = try Self.settingOrder(to, kind: kind, in: try currentBytes(path, expected: fingerprint))
        payloads[steps.count] = .file(data)
        steps.append(.reorder(path: path, kind: kind, from: from, before: fingerprint, after: Fingerprint(data)))
    }

    /// The file's bytes, provided it still matches the fingerprint the operation is based on.
    private func currentBytes(_ path: String, expected: Fingerprint) throws -> Data {
        guard let data = try? Data(contentsOf: root.appendingPathComponent(path)) else { throw CollectionError.missing(path: path) }
        guard Fingerprint(data) == expected else { throw CollectionError.modifiedExternally(path: path) }
        return data
    }

    private func nextOrder(in parent: UUID?) -> Int {
        (snapshot.children(of: parent).map { $0.sortKey.0 }.max() ?? 0) + Self.orderStep
    }

    private func newDirectoryPath(for name: String, id: UUID, in parent: String) -> String {
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(parent).path)) ?? [])
        let name = FileNaming.folderDirectoryName(for: name, id: id, existing: existing, atRoot: parent.isEmpty)
        return parent.isEmpty ? name : "\(parent)/\(name)"
    }

    private func stagingPath(for directory: String) -> String {
        let parent = (directory as NSString).deletingLastPathComponent
        let name = ".\((directory as NSString).lastPathComponent).\(UUID().uuidString).tavo-staging"
        return parent.isEmpty ? name : "\(parent)/\(name)"
    }
}
