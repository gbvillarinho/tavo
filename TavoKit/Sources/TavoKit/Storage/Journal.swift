import Foundation

/// The intent of one multi-file operation, written before its first step and removed after its last.
///
/// It records paths, `order` values and fingerprints only, never file contents, so it can't hold
/// credentials. Each step is one atomic rename or file replacement. If Tavo stops before the record is
/// removed, recovery undoes the steps that were applied, unless the last step was already applied
/// (then the operation was complete and only its record remained).
struct JournalRecord: Codable, Equatable {
    enum Kind: String, Codable {
        case request, folder, environment
    }

    enum Step: Codable, Equatable {
        /// Rewrite `path` with a new `order`; `from` is the previous order.
        case reorder(path: String, kind: Kind, from: Int, before: Fingerprint, after: Fingerprint)
        /// Rename a file or folder directory. `checked` is the file whose fingerprint was verified first
        /// (the file itself, or the folder's `folder.json`), given relative to `from`.
        case rename(from: String, to: String, checked: String, expected: Fingerprint)
        /// Create a new file.
        case add(path: String, after: Fingerprint)
        /// Build a directory at the hidden `staging` path, then rename it to `final`.
        case createDirectory(staging: String, final: String)
    }

    var id: UUID
    var root: String
    var steps: [Step]
}

/// What a step writes, kept in memory only.
enum StepPayload {
    case file(Data)
    /// Relative path inside the new directory → bytes.
    case tree([String: Data])
}

struct SimulatedCrash: Error {}

extension CollectionStore {
    /// Tests only: make the next multi-file operations stop after `steps` steps, as a crash would.
    func simulateCrash(afterSteps steps: Int?) {
        simulatedCrashAfterSteps = steps
    }

    /// Runs `steps` with a journal: the operation either completes or is undone, even across a crash.
    /// Each step re-checks the files it touches, so an external change stops the operation and the
    /// steps already applied are undone. An uncoordinated writer that changes a file between that check
    /// and the step's rename can still be replaced, as with single-file saves.
    func perform(_ steps: [JournalRecord.Step], payloads: [Int: StepPayload]) throws {
        guard let journalDirectory else {
            throw CollectionError.writeFailed(path: root.path, reason: "This collection was opened read-only.")
        }
        let record = JournalRecord(id: UUID(), root: root.path, steps: steps)
        let journalURL = journalDirectory.appendingPathComponent("\(record.id.uuidString).json")
        do {
            try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try CollectionFile.write(try CollectionFile.encode(record), to: journalURL, replacing: false)
        } catch {
            throw CollectionError.writeFailed(path: journalURL.path, reason: error.localizedDescription)
        }

        var applied = 0
        do {
            for (index, step) in steps.enumerated() {
                if simulatedCrashAfterSteps == applied { throw SimulatedCrash() }
                try apply(step, payload: payloads[index])
                applied += 1
            }
            if simulatedCrashAfterSteps == applied { throw SimulatedCrash() }
        } catch let crash as SimulatedCrash {
            throw crash
        } catch {
            _ = undo(steps.prefix(applied))
            try? FileManager.default.removeItem(at: journalURL)
            throw error
        }
        try? FileManager.default.removeItem(at: journalURL)
    }

    /// Whether `journalDirectory` holds a record of an unfinished multi-file operation on the collection at
    /// `root`. Read-only: export refuses such a collection rather than recovering it as a side effect.
    public static func hasInterruptedOperations(root: URL, journalDirectory: URL) -> Bool {
        let path = root.standardizedFileURL.resolvingSymlinksInPath().path
        let names = (try? FileManager.default.contentsOfDirectory(atPath: journalDirectory.path)) ?? []
        return names.contains { name in
            guard name.hasSuffix(".json"), let data = try? Data(contentsOf: journalDirectory.appendingPathComponent(name)),
                  let record = try? JSONDecoder().decode(JournalRecord.self, from: data) else { return false }
            return record.root == path
        }
    }

    /// Finishes or undoes operations on this collection that were interrupted (for example by a crash),
    /// then reloads. Files changed outside Tavo since are left as they are and reported.
    public func recoverInterruptedOperations() throws -> [CollectionIssue] {
        guard let journalDirectory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: journalDirectory.path)
        else { return [] }
        var issues: [CollectionIssue] = []
        var recovered = false
        for name in names.sorted() where name.hasSuffix(".json") {
            let url = journalDirectory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let record = try? JSONDecoder().decode(JournalRecord.self, from: data),
                  record.root == root.path
            else { continue }
            if let last = record.steps.last, isApplied(last) {
                // Complete except for removing the record: keep the result.
            } else {
                issues += undo(record.steps[...])
            }
            try? FileManager.default.removeItem(at: url)
            recovered = true
        }
        if recovered { try reload() }
        return issues
    }

    // MARK: Steps

    private func apply(_ step: JournalRecord.Step, payload: StepPayload?) throws {
        let fileManager = FileManager.default
        switch step {
        case .reorder(let path, _, _, let before, _):
            guard case .file(let data) = payload else { return }
            let url = root.appendingPathComponent(path)
            guard let current = try? Data(contentsOf: url) else { throw CollectionError.missing(path: path) }
            guard Fingerprint(current) == before else { throw CollectionError.modifiedExternally(path: path) }
            try commit(data, to: url, path: path, replacing: true)

        case .rename(let from, let to, let checked, let expected):
            let checkedPath = checked.isEmpty ? from : "\(from)/\(checked)"
            guard Fingerprint.ofFile(at: root.appendingPathComponent(checkedPath)) == expected else {
                throw fileManager.fileExists(atPath: root.appendingPathComponent(from).path)
                    ? CollectionError.modifiedExternally(path: checkedPath) : CollectionError.missing(path: from)
            }
            try rename(from, to)

        case .add(let path, _):
            guard case .file(let data) = payload else { return }
            try commit(data, to: root.appendingPathComponent(path), path: path, replacing: false)

        case .createDirectory(let staging, let final):
            guard case .tree(let files) = payload else { return }
            let stagingURL = root.appendingPathComponent(staging)
            do {
                try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: false)
                for (relative, data) in files.sorted(by: { $0.key < $1.key }) {
                    let url = stagingURL.appendingPathComponent(relative)
                    try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try CollectionFile.write(data, to: url, replacing: false)
                }
                try rename(staging, final)
            } catch {
                try? fileManager.removeItem(at: stagingURL)
                if let error = error as? CollectionError { throw error }
                throw CollectionError.writeFailed(path: final, reason: error.localizedDescription)
            }
        }
    }

    private func rename(_ from: String, _ to: String) throws {
        if renamex_np(root.appendingPathComponent(from).path, root.appendingPathComponent(to).path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            throw code == EEXIST ? CollectionError.alreadyExists(path: to) : CollectionError.writeFailed(path: to, reason: POSIXError(code).localizedDescription)
        }
    }

    private func isApplied(_ step: JournalRecord.Step) -> Bool {
        let fileManager = FileManager.default
        func exists(_ path: String) -> Bool { fileManager.fileExists(atPath: root.appendingPathComponent(path).path) }
        switch step {
        case .reorder(let path, _, _, _, let after): return Fingerprint.ofFile(at: root.appendingPathComponent(path)) == after
        case .rename(let from, let to, _, _): return exists(to) && !exists(from)
        case .add(let path, let after): return Fingerprint.ofFile(at: root.appendingPathComponent(path)) == after
        case .createDirectory(let staging, let final): return exists(final) && !exists(staging)
        }
    }

    /// Undoes applied steps, last first. A step whose files no longer look the way Tavo left them is
    /// skipped and reported: those files were changed outside Tavo and are preserved.
    private func undo(_ steps: ArraySlice<JournalRecord.Step>) -> [CollectionIssue] {
        let fileManager = FileManager.default
        func exists(_ path: String) -> Bool { fileManager.fileExists(atPath: root.appendingPathComponent(path).path) }
        var issues: [CollectionIssue] = []
        func report(_ path: String) {
            issues.append(CollectionIssue(path: path, message: "An interrupted operation could not be undone here because the file changed outside Tavo. It was left as it is."))
        }

        for step in steps.reversed() {
            switch step {
            case .reorder(let path, let kind, let from, let before, let after):
                let url = root.appendingPathComponent(path)
                guard let current = try? Data(contentsOf: url) else { if exists(path) { report(path) }; continue }
                let fingerprint = Fingerprint(current)
                if fingerprint == before { continue }
                guard fingerprint == after, let restored = try? Self.settingOrder(from, kind: kind, in: current) else { report(path); continue }
                do { try commit(restored, to: url, path: path, replacing: true) } catch { report(path) }

            case .rename(let from, let to, _, _):
                if exists(from) && !exists(to) { continue }
                guard exists(to) && !exists(from), (try? rename(to, from)) != nil else { report(to); continue }

            case .add(let path, let after):
                guard exists(path) else { continue }
                guard Fingerprint.ofFile(at: root.appendingPathComponent(path)) == after,
                      unlink(root.appendingPathComponent(path).path) == 0
                else { report(path); continue }

            case .createDirectory(let staging, _):
                // The hidden staging directory has a unique name and is never visible as part of the
                // collection, so it is safe to remove. A completed directory is kept (see `isApplied`).
                if exists(staging) { try? fileManager.removeItem(at: root.appendingPathComponent(staging)) }
            }
        }
        return issues
    }

    /// The file with its `order` replaced. The number is edited in place, so everything else keeps its
    /// bytes: a reorder is a one-line Git diff and undoing it restores the exact original. A file without
    /// exactly one top-level `order` key is re-encoded canonically instead.
    static func settingOrder(_ order: Int, kind: JournalRecord.Kind, in data: Data) throws -> Data {
        let encoded: Data
        switch kind {
        case .request:
            var document = try JSONDecoder().decode(RequestDocument.self, from: data)
            document.order = order
            encoded = try CollectionFile.encode(document)
        case .folder:
            var manifest = try JSONDecoder().decode(FolderManifest.self, from: data)
            manifest.order = order
            encoded = try CollectionFile.encode(manifest)
        case .environment:
            var document = try JSONDecoder().decode(EnvironmentDocument.self, from: data)
            document.order = order
            encoded = try CollectionFile.encode(document)
        }
        guard let range = topLevelOrderNumber(in: data) else { return encoded }
        var result = data
        result.replaceSubrange(range, with: Data(String(order).utf8))
        return result
    }

    /// Byte range of the number after the only top-level `"order":` key.
    private static func topLevelOrderNumber(in data: Data) -> Range<Data.Index>? {
        let bytes = [UInt8](data)
        let key = Array("order".utf8)
        var depth = 0
        var lastKey: Range<Int>?
        var found: [Range<Int>] = []
        var i = 0
        while i < bytes.count {
            switch bytes[i] {
            case UInt8(ascii: "\""):
                let start = i + 1
                i += 1
                while i < bytes.count, bytes[i] != UInt8(ascii: "\"") {
                    if bytes[i] == UInt8(ascii: "\\") { i += 1 }
                    i += 1
                }
                lastKey = depth == 1 ? start..<i : nil
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1; lastKey = nil
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1; lastKey = nil
            case UInt8(ascii: ":"):
                if let name = lastKey, bytes[name].elementsEqual(key) {
                    var start = i + 1
                    while start < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[start]) { start += 1 }
                    var end = start
                    while end < bytes.count, (bytes[end] >= 0x30 && bytes[end] <= 0x39) || bytes[end] == UInt8(ascii: "-") { end += 1 }
                    // A fraction or exponent ("1e3") is left to the canonical fallback.
                    let plainInteger = end == bytes.count || ![UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E")].contains(bytes[end])
                    found.append(end > start && plainInteger ? start..<end : 0..<0)
                }
                lastKey = nil
            case 0x20, 0x09, 0x0A, 0x0D: break
            default: lastKey = nil
            }
            i += 1
        }
        guard found.count == 1, let range = found.first, !range.isEmpty else { return nil }
        return data.startIndex + range.lowerBound ..< data.startIndex + range.upperBound
    }
}
