import Foundation

/// Publishes a reviewed export. The complete result is staged in a private hidden sibling on the
/// destination volume, read back and compared, and then moved into place with one rename:
/// - a new file or directory is published exclusively and never replaces anything that appeared meanwhile;
/// - an existing regular file is replaced only when the caller passes the fingerprint it reviewed and the
///   file still has it;
/// - an existing directory is never replaced (that could delete unrelated contents): choose a new name.
/// Every operation is relative to a descriptor of the destination's parent and refuses symbolic links.
/// Before the rename, an error or cancellation removes the stage this call created and nothing else.
/// After it, the export has succeeded, even if cancellation arrived too late. If the process dies while
/// staging, a hidden `.…tavo-export` item can remain; Tavo never deletes one it didn't create in this call.
public enum ExportPublisher {
    /// The state of a destination before publishing, for the review and for the Replace decision.
    public enum Destination: Equatable, Sendable {
        case available
        /// A regular file exists; replacing it needs this fingerprint.
        case existingFile(Fingerprint)
        case existingDirectory
        case unusable(String)
    }

    public static func inspect(_ destination: URL) -> Destination {
        var info = stat()
        guard lstat(destination.path, &info) == 0 else {
            return errno == ENOENT ? .available : .unusable(String(cString: strerror(errno)))
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return Fingerprint.ofFile(at: destination).map(Destination.existingFile) ?? .unusable("It can't be read.")
        case S_IFDIR: return .existingDirectory
        case S_IFLNK: return .unusable("It is a symbolic link.")
        default: return .unusable("It is not a regular file or folder.")
        }
    }

    /// Writes `plan` at `destination` and returns the published URL. `replacing` is the fingerprint of the
    /// existing file the user agreed to replace; without it, publishing never replaces anything.
    @discardableResult
    public static func publish(_ plan: ExportPlan, to destination: URL, allowLossy: Bool, replacing reviewed: Fingerprint? = nil) throws -> URL {
        let blockers = plan.blockers(allowLossy: allowLossy)
        guard blockers.isEmpty else { throw ExportError.blocked(blockers) }
        guard plan.artifact.layout != .text else { throw ExportError.destination("cURL output is text for standard output or the clipboard.") }
        try Task.checkCancellation()
        try plan.source.revalidate()

        let name = destination.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw ExportError.destination("“\(name)” can't be used as a name.")
        }
        let parent = destination.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        let target = parent.appendingPathComponent(name)
        let root = plan.source.root.standardizedFileURL.resolvingSymlinksInPath().path
        if target.path == root || target.path.hasPrefix(root + "/") || root.hasPrefix(target.path + "/") {
            throw ExportError.destination("Choose a location outside the collection being exported.")
        }

        let parentFD = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else { throw ExportError.destination("“\(parent.path)” can't be opened: \(String(cString: strerror(errno))).") }
        defer { close(parentFD) }

        try checkTarget(name, in: parentFD, layout: plan.artifact.layout, reviewed: reviewed)

        let stage = ".\(name).\(UUID().uuidString).tavo-export"
        var committed = false
        defer { if !committed { removeStage(stage, in: parentFD, parent: parent) } }
        do {
            switch plan.artifact.layout {
            case .file:
                guard let file = plan.artifact.files.first, plan.artifact.files.count == 1 else { throw ExportError.writeFailed("Nothing to write.") }
                try writeFile(file.data, named: stage, in: parentFD)
                guard try readFile(at: stage, in: parentFD) == file.data else { throw ExportError.writeFailed("The staged file didn't read back as written.") }
                // A replaced file keeps its permission bits, so exporting over it never widens access.
                var existing = stat()
                if reviewed != nil, fstatat(parentFD, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                    _ = fchmodat(parentFD, stage, existing.st_mode & 0o777, AT_SYMLINK_NOFOLLOW)
                }
            case .directory:
                guard mkdirat(parentFD, stage, 0o755) == 0 else { throw posix("create the staging folder") }
                let stageFD = openat(parentFD, stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard stageFD >= 0 else { throw posix("open the staging folder") }
                defer { close(stageFD) }
                for file in plan.artifact.files {
                    try Task.checkCancellation()
                    try writeFile(file.data, at: file.path, in: stageFD)
                }
                // Validate the staged tree against the plan before it becomes visible.
                for file in plan.artifact.files {
                    guard try readFile(at: file.path, in: stageFD) == file.data else { throw ExportError.writeFailed("A staged file didn't read back as written.") }
                }
                _ = fcntl(stageFD, F_FULLFSYNC)
            case .text:
                break
            }
            try Task.checkCancellation()
            try plan.source.revalidate()
            try checkTarget(name, in: parentFD, layout: plan.artifact.layout, reviewed: reviewed)
            let flags: UInt32 = reviewed == nil ? UInt32(RENAME_EXCL) : 0
            guard renameatx_np(parentFD, stage, parentFD, name, flags) == 0 else {
                if errno == EEXIST { throw ExportError.destination("“\(name)” appeared while exporting. Nothing was replaced; choose another name.") }
                throw posix("move the export into place")
            }
            committed = true
        } catch is CancellationError {
            throw ExportError.cancelled
        }
        return target
    }

    private static func checkTarget(_ name: String, in parentFD: Int32, layout: ExportArtifact.Layout, reviewed: Fingerprint?) throws {
        var info = stat()
        guard fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            guard errno == ENOENT else { throw posix("inspect “\(name)”") }
            return
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG where layout == .file:
            guard let reviewed else { throw ExportError.destination("“\(name)” already exists. Choose Replace to overwrite it, or another name.") }
            let current = try readFile(at: name, in: parentFD)
            guard Fingerprint(current) == reviewed else {
                throw ExportError.destination("“\(name)” changed since you chose to replace it. Nothing was written; review it and try again.")
            }
        case S_IFDIR:
            throw ExportError.destination("A folder named “\(name)” already exists. Choose a new name; Tavo never replaces a folder.")
        case S_IFLNK:
            throw ExportError.destination("“\(name)” is a symbolic link. Choose another name.")
        default:
            throw ExportError.destination("“\(name)” already exists. Choose another name.")
        }
    }

    /// Writes `data` to the relative `path` below `directoryFD`, creating intermediate folders, never
    /// following links and never replacing an existing item.
    private static func writeFile(_ data: Data, at path: String, in directoryFD: Int32) throws {
        let components = path.split(separator: "/").map(String.init)
        guard !components.isEmpty, !components.contains(where: { $0 == "." || $0 == ".." || $0.isEmpty }) else {
            throw ExportError.writeFailed("Invalid path in the export.")
        }
        var fd = directoryFD
        var opened: [Int32] = []
        defer { opened.forEach { close($0) } }
        for component in components.dropLast() {
            if mkdirat(fd, component, 0o755) != 0 && errno != EEXIST { throw posix("create a folder") }
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw posix("open a folder") }
            opened.append(next)
            fd = next
        }
        try writeFile(data, named: components.last!, in: fd)
    }

    private static func writeFile(_ data: Data, named name: String, in directoryFD: Int32) throws {
        let fd = openat(directoryFD, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw posix("create a file") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            guard fsync(fd) == 0 else { throw posix("flush a file") }
            try handle.close()
        } catch let error as ExportError {
            throw error
        } catch {
            throw ExportError.writeFailed(error.localizedDescription)
        }
    }

    private static func readFile(at path: String, in directoryFD: Int32) throws -> Data {
        let fd = openat(directoryFD, path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posix("read back a file") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            return try handle.readToEnd() ?? Data()
        } catch {
            throw ExportError.writeFailed(error.localizedDescription)
        }
    }

    /// Removes the stage this call created, by its exact name, without following links.
    private static func removeStage(_ stage: String, in parentFD: Int32, parent: URL) {
        var info = stat()
        guard fstatat(parentFD, stage, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        if info.st_mode & S_IFMT == S_IFDIR {
            try? FileManager.default.removeItem(at: parent.appendingPathComponent(stage))
        } else {
            unlinkat(parentFD, stage, 0)
        }
    }

    private static func posix(_ action: String) -> ExportError {
        let code = errno
        if code == ENOSPC { return .writeFailed("The disk is full.") }
        if code == EACCES || code == EPERM || code == EROFS { return .destination("Tavo doesn't have permission to write there (\(String(cString: strerror(code)))).") }
        return .writeFailed("Couldn't \(action): \(String(cString: strerror(code))).")
    }
}
