import Foundation
import Security

/// A fresh directory under the system temporary directory, removed after `body` returns.
public func withTemporaryDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("TavoTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url) }
    return try await body(url.resolvingSymlinksInPath())
}

public enum TestResources {
    public static func url(_ name: String) -> URL {
        Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Resources")!
    }

    /// Directory holding the products of the current SwiftPM build (where `tavo` is linked).
    public static var productsDirectory: URL {
        Bundle.module.bundleURL.deletingLastPathComponent()
    }

    /// A synthetic self-signed identity for 127.0.0.1, imported into memory only (never the keychain).
    public static func selfSignedIdentity() throws -> SecIdentity {
        let data = try Data(contentsOf: url("self-signed-identity.p12"))
        let options: [String: Any] = [kSecImportExportPassphrase as String: "tavo-test", kSecImportToMemoryOnly as String: true]
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let first = (items as? [[String: Any]])?.first,
              let identity = first[kSecImportItemIdentity as String]
        else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return identity as! SecIdentity
    }
}
