import CryptoKit
import Foundation

/// Reading and writing one canonical collection file.
enum CollectionFile {
    /// Suffix of in-progress write files. A crash can leave one behind; it is hidden and ignored on
    /// open, never deleted, because Tavo cannot prove it created a file with that name.
    static let temporarySuffix = ".tavo-tmp"

    /// Canonical bytes: Foundation's sorted, pretty-printed JSON plus a trailing newline.
    /// The format is pinned by golden tests so an OS change in JSONEncoder output is caught.
    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    enum ReadError: Error, Equatable {
        case invalid(String)
        case newerSchema(Int)
    }

    /// Decodes a file and reports keys this version does not understand, so callers can refuse to
    /// rewrite it (Codable would silently drop them on the next save).
    static func decode<T: Codable>(_ type: T.Type, from data: Data) throws(ReadError) -> (value: T, unknownKeys: [String]) {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw .invalid("Not valid JSON: \((error as NSError).userInfo[NSDebugDescriptionErrorKey] ?? error.localizedDescription)")
        }
        guard let dictionary = object as? [String: Any] else { throw .invalid("Expected a JSON object at the top level.") }
        guard let version = dictionary["schemaVersion"] as? Int, version >= 1 else {
            throw .invalid("Missing or invalid “schemaVersion”.")
        }
        guard version <= supportedSchemaVersion else { throw .newerSchema(version) }

        let value: T
        do {
            value = try JSONDecoder().decode(T.self, from: data)
        } catch let error as DecodingError {
            throw .invalid(describe(error))
        } catch {
            throw .invalid(error.localizedDescription)
        }

        guard let reencoded = try? JSONSerialization.jsonObject(with: encode(value)) else {
            throw .invalid("Could not re-encode the file for verification.")
        }
        return (value, unknownKeyPaths(in: object, comparedTo: reencoded))
    }

    /// Key paths present in `original` but absent after a decode/encode round trip.
    static func unknownKeyPaths(in original: Any, comparedTo known: Any, path: String = "") -> [String] {
        switch (original, known) {
        case let (original as [String: Any], known as [String: Any]):
            return original.keys.sorted().flatMap { key -> [String] in
                let keyPath = path.isEmpty ? key : "\(path).\(key)"
                guard let knownValue = known[key] else { return original[key] is NSNull ? [] : [keyPath] }
                return unknownKeyPaths(in: original[key]!, comparedTo: knownValue, path: keyPath)
            }
        case let (original as [Any], known as [Any]):
            return zip(original, known).enumerated().flatMap { index, pair in
                unknownKeyPaths(in: pair.0, comparedTo: pair.1, path: "\(path)[\(index)]")
            }
        default:
            return []
        }
    }

    private static func describe(_ error: DecodingError) -> String {
        func location(_ path: [any CodingKey]) -> String {
            path.isEmpty ? "" : " at “\(path.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: "."))”"
        }
        switch error {
        case .dataCorrupted(let context):
            return context.debugDescription + location(context.codingPath)
        case .keyNotFound(let key, let context):
            return "Missing “\(key.stringValue)”" + location(context.codingPath)
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            return "Unexpected value" + location(context.codingPath)
        @unknown default:
            return error.localizedDescription
        }
    }

    /// Writes through a same-directory temporary file, flushed to disk, then renamed into place.
    /// With `replacing == false` the rename fails instead of replacing a file that appeared meanwhile.
    /// Atomic for readers, but it cannot stop another process writing between a caller's check and the rename.
    /// New files are owner-only (0600); a replaced file keeps its permission bits, so a save never widens them.
    static func write(_ data: Data, to url: URL, replacing: Bool) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)\(temporarySuffix)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(errno) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            var existing = stat()
            if replacing, stat(url.path, &existing) == 0, fchmod(descriptor, existing.st_mode & 0o777) != 0 {
                throw POSIXError(errno)
            }
            try handle.write(contentsOf: data)
            // F_FULLFSYNC flushes the drive cache too; fall back to fsync where unsupported (e.g. network volumes).
            if fcntl(descriptor, F_FULLFSYNC) != 0 { try handle.synchronize() }
            try handle.close()
        } catch {
            unlink(temporary.path)
            throw error
        }
        if renamex_np(temporary.path, url.path, replacing ? 0 : UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            unlink(temporary.path)
            throw POSIXError(code)
        }
    }
}

extension POSIXError {
    init(_ code: Int32) {
        self.init(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

/// The SHA-256 of a file's bytes as Tavo last read or wrote them. Saves and multi-file operations
/// compare it with the file on disk, so a change made elsewhere is never overwritten unseen.
public struct Fingerprint: Hashable, Sendable, Codable, CustomStringConvertible {
    public let digest: String

    public init(_ data: Data) {
        digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public init(digest: String) {
        self.digest = digest
    }

    public var description: String { String(digest.prefix(12)) }

    /// The fingerprint of the file at `url`, or `nil` if it can't be read.
    public static func ofFile(at url: URL) -> Fingerprint? {
        (try? Data(contentsOf: url)).map(Fingerprint.init)
    }
}
