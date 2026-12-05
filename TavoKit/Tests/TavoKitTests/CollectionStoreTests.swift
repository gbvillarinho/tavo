import Foundation
import Testing
import TavoKit
import TavoTestSupport

@Suite("Collection storage")
struct CollectionStoreTests {
    static let collectionID = UUID(uuidString: "0B6F2C1E-3D8A-4E5B-9C7D-1A2B3C4D5E6F")!
    static let requestID = UUID(uuidString: "E452DF96-94C7-4667-B746-4B98C21E2211")!

    static let listUsers = RequestDocument(
        id: requestID, name: "List users",
        http: HTTPRequest(
            url: "http://127.0.0.1:8080/v1/users",
            query: [KeyValue(name: "limit", value: "20"), KeyValue(name: "tag", value: "a", enabled: false)],
            headers: [KeyValue(name: "Accept", value: "application/json")]
        )
    )

    // MARK: Format

    @Test func savedFilesHaveTheCanonicalFormat() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("identity-api")
            let store = try await CollectionStore.create(at: root, name: "Identity API", id: Self.collectionID)
            try await store.save(Self.listUsers)

            #expect(try String(contentsOf: root.appendingPathComponent("collection.json"), encoding: .utf8) == """
                {
                  "auth" : {
                    "type" : "none"
                  },
                  "id" : "0B6F2C1E-3D8A-4E5B-9C7D-1A2B3C4D5E6F",
                  "name" : "Identity API",
                  "schemaVersion" : 1,
                  "variables" : [

                  ]
                }

                """)
            #expect(try String(contentsOf: root.appendingPathComponent("list-users.request.json"), encoding: .utf8) == """
                {
                  "auth" : {
                    "type" : "inherit"
                  },
                  "http" : {
                    "body" : {
                      "type" : "none"
                    },
                    "headers" : [
                      {
                        "enabled" : true,
                        "name" : "Accept",
                        "value" : "application/json"
                      }
                    ],
                    "method" : "GET",
                    "query" : [
                      {
                        "enabled" : true,
                        "name" : "limit",
                        "value" : "20"
                      },
                      {
                        "enabled" : false,
                        "name" : "tag",
                        "value" : "a"
                      }
                    ],
                    "url" : "http://127.0.0.1:8080/v1/users"
                  },
                  "id" : "E452DF96-94C7-4667-B746-4B98C21E2211",
                  "name" : "List users",
                  "order" : 1024,
                  "protocol" : "http",
                  "schemaVersion" : 1
                }

                """)
        }
    }

    @Test func handWrittenMinimalFileLoadsWithDefaults() async throws {
        try await withTemporaryDirectory { root in
            try write(#"{"schemaVersion": 1, "id": "0b6f2c1e-3d8a-4e5b-9c7d-1a2b3c4d5e6f", "name": "API"}"#, "collection.json", in: root)
            try write(#"{"schemaVersion": 1, "id": "e452df96-94c7-4667-b746-4b98c21e2211", "protocol": "http", "http": {"url": "http://x/"}}"#, "a.request.json", in: root)
            let snapshot = try await CollectionStore.open(at: root).snapshot
            let request = try #require(snapshot.request(Self.requestID))
            #expect(request.document.http == HTTPRequest(method: "GET", url: "http://x/"))
            #expect(request.document.auth == .inherit)
            #expect(request.restriction == nil)
            #expect(snapshot.issues.isEmpty)
        }
    }

    // MARK: Round trip and order

    @Test func savedRequestReopensIdentically() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let document = RequestDocument(name: "Create — “ünïcode” order", http: HTTPRequest(
                method: "POST", url: "http://127.0.0.1:8080/orders",
                query: [KeyValue(name: "a", value: "1"), KeyValue(name: "a", value: "2"), KeyValue(name: "empty", value: ""), KeyValue(name: "off", value: "x", enabled: false)],
                headers: [KeyValue(name: "X-Tag", value: "1"), KeyValue(name: "x-tag", value: "2"), KeyValue(name: "", value: "")],
                body: .text("{\n  \"emoji\": \"🙂\", \"quote\": \"\\\"\"\n}", contentType: "application/json")
            ))
            let saved = try await CollectionStore.create(at: root, name: "API").save(document)

            let reopened = try #require(await CollectionStore.open(at: root).snapshot.request(document.id))
            #expect(reopened.document == saved.document)
            #expect(reopened.document.http == document.http)
        }
    }

    @Test func newRequestsAppearAfterExistingOnes() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            for name in ["Zulu", "Alpha", "Mike"] {
                try await store.save(RequestDocument(name: name, http: HTTPRequest(url: "http://x/")))
            }
            let names = try await CollectionStore.open(at: root).snapshot.children(of: nil).compactMap { node -> String? in
                if case .request(let request) = node { return request.document.name }
                return nil
            }
            #expect(names == ["Zulu", "Alpha", "Mike"])
        }
    }

    @Test func requestsInFoldersLoadUnderTheirFolderAndSaveIntoIt() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            _ = try await CollectionStore.create(at: root, name: "API")
            let folderID = UUID()
            try write(#"{"schemaVersion": 1, "id": "\#(folderID)", "name": "Users", "order": 2048}"#, "users/folder.json", in: root)
            try write(#"{"schemaVersion": 1, "id": "\#(Self.requestID)", "name": "List", "protocol": "http"}"#, "users/list.request.json", in: root)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("environments"), withIntermediateDirectories: true)

            let store = try await CollectionStore.open(at: root)
            let added = try await store.save(RequestDocument(name: "Create", http: HTTPRequest(url: "http://x/")), in: folderID)
            #expect(added.relativePath == "users/create.request.json")

            let snapshot = try await CollectionStore.open(at: root).snapshot
            #expect(snapshot.folders.map(\.manifest.name) == ["Users"])
            #expect(snapshot.children(of: folderID).map(\.id) == [Self.requestID, added.id])
            #expect(snapshot.children(of: nil).map(\.id) == [folderID])
        }
    }

    // MARK: Never overwrite or discard

    @Test func externalEditIsNotOverwritten() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let entry = try await store.save(Self.listUsers)
            let file = root.appendingPathComponent(entry.relativePath)

            var external = try String(contentsOf: file, encoding: .utf8)
            external = external.replacingOccurrences(of: "List users", with: "Edited elsewhere")
            try external.write(to: file, atomically: true, encoding: .utf8)

            var edited = Self.listUsers
            edited.name = "Edited in Tavo"
            await #expect(throws: CollectionError.modifiedExternally(path: entry.relativePath)) { try await store.save(edited) }
            #expect(try String(contentsOf: file, encoding: .utf8) == external)
        }
    }

    @Test func externallyDeletedFileIsReportedNotRecreated() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let entry = try await store.save(Self.listUsers)
            try FileManager.default.removeItem(at: root.appendingPathComponent(entry.relativePath))

            await #expect(throws: CollectionError.missing(path: entry.relativePath)) { try await store.save(Self.listUsers) }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(entry.relativePath).path))
        }
    }

    struct UnreadableCase: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let contents: String
    }

    @Test("Unreadable files are reported, left untouched, and do not block the rest", arguments: [
        UnreadableCase(testDescription: "malformed JSON", contents: #"{"schemaVersion": 1, "id": "#),
        UnreadableCase(testDescription: "newer schema", contents: #"{"schemaVersion": 2, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http"}"#),
        UnreadableCase(testDescription: "missing schema version", contents: #"{"id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http"}"#),
        UnreadableCase(testDescription: "unsupported protocol", contents: #"{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "grpc"}"#),
        UnreadableCase(testDescription: "unsupported body", contents: #"{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http", "http": {"body": {"type": "multipart"}}}"#),
        UnreadableCase(testDescription: "unsupported auth", contents: #"{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http", "auth": {"type": "oauth2"}}"#),
        UnreadableCase(testDescription: "not an object", contents: "[]"),
    ])
    func unreadableFile(_ testCase: UnreadableCase) async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let good = try await store.save(RequestDocument(name: "Good", http: HTTPRequest(url: "http://x/")))
            try write(testCase.contents, "bad.request.json", in: root)

            let reopened = try await CollectionStore.open(at: root)
            let snapshot = await reopened.snapshot
            #expect(snapshot.requests.map(\.id) == [good.id])
            #expect(snapshot.issues.map(\.path) == ["bad.request.json"])

            var renamed = good.document
            renamed.name = "Still good"
            try await reopened.save(renamed)
            #expect(try String(contentsOf: root.appendingPathComponent("bad.request.json"), encoding: .utf8) == testCase.contents)
        }
    }

    @Test func unknownFieldsMakeTheFileReadOnlyAndUnsendable() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            _ = try await CollectionStore.create(at: root, name: "API")
            let contents = #"{"schemaVersion": 1, "id": "\#(Self.requestID)", "protocol": "http", "http": {"url": "http://x/", "settings": {"timeout": 5}}, "docs": "kept"}"#
            try write(contents, "future.request.json", in: root)

            let store = try await CollectionStore.open(at: root)
            let entry = try #require(await store.snapshot.request(Self.requestID))
            #expect(entry.restriction == .unsupportedContent(["docs", "http.settings"]))
            #expect(!entry.canSend)
            await #expect(throws: CollectionError.self) { try await store.save(entry.document) }
            #expect(try String(contentsOf: root.appendingPathComponent("future.request.json"), encoding: .utf8) == contents)
        }
    }

    @Test func duplicateIDsAreReadOnlyAndReported() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let entry = try await store.save(Self.listUsers)
            try FileManager.default.copyItem(at: root.appendingPathComponent(entry.relativePath), to: root.appendingPathComponent("copy.request.json"))

            let reopened = try await CollectionStore.open(at: root)
            let snapshot = await reopened.snapshot
            #expect(snapshot.requests.count == 2)
            #expect(snapshot.requests.allSatisfy { $0.restriction == .duplicateID })
            #expect(Set(snapshot.issues.map(\.path)) == ["copy.request.json", "list-users.request.json"])
            await #expect(throws: CollectionError.self) { try await reopened.save(Self.listUsers) }
        }
    }

    @Test func symbolicLinkOutsideTheCollectionIsNotFollowed() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            _ = try await CollectionStore.create(at: root, name: "API")
            let outside = directory.appendingPathComponent("outside.request.json")
            let contents = #"{"schemaVersion": 1, "id": "\#(Self.requestID)", "protocol": "http"}"#
            try contents.write(to: outside, atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.request.json"), withDestinationURL: outside)
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked-folder"), withDestinationURL: directory)

            let snapshot = try await CollectionStore.open(at: root).snapshot
            #expect(snapshot.requests.isEmpty)
            #expect(Set(snapshot.issues.map(\.path)) == ["link.request.json", "linked-folder"])
            #expect(try String(contentsOf: outside, encoding: .utf8) == contents)
        }
    }

    @Test func symbolicLinkInsideTheCollectionIsReadOnly() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let entry = try await store.save(Self.listUsers)
            try FileManager.default.moveItem(at: root.appendingPathComponent(entry.relativePath), to: root.appendingPathComponent("real.json"))
            let link = root.appendingPathComponent("alias.request.json")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real.json")

            let reopened = try await CollectionStore.open(at: root)
            #expect(await reopened.snapshot.request(Self.requestID)?.restriction == .symbolicLink)
            await #expect(throws: CollectionError.self) { try await reopened.save(Self.listUsers) }
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "real.json")
        }
    }

    // MARK: Credentials

    @Test func credentialValuesAreRefusedUnlessExplicitlyAllowed() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let document = RequestDocument(name: "Me", http: HTTPRequest(
                url: "http://x/me",
                query: [KeyValue(name: "access_token", value: "test-query-token"), KeyValue(name: "page", value: "1")],
                headers: [KeyValue(name: "Authorization", value: "Bearer test-token"), KeyValue(name: "X-Api-Key", value: "", enabled: true)]
            ))

            await #expect(throws: CollectionError.containsSensitiveValues(["Authorization (header)", "access_token (query parameter)"])) {
                try await store.save(document)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["collection.json"])

            var stripped = document
            stripped.http = document.http.removingSensitiveValues()
            let entry = try await store.save(stripped)
            let saved = try String(contentsOf: root.appendingPathComponent(entry.relativePath), encoding: .utf8)
            #expect(!saved.contains("test-token") && !saved.contains("test-query-token"))
            #expect(saved.contains("Authorization") && saved.contains("\"page\""))

            try await store.save(document, allowingSensitiveValues: true)
            #expect(try String(contentsOf: root.appendingPathComponent(entry.relativePath), encoding: .utf8).contains("Bearer test-token"))
        }
    }

    // MARK: File names and creation

    @Test("Request names become safe file names inside the collection", arguments: [
        ("../../etc/passwd", "etc-passwd.request.json"),
        ("", "request.request.json"),
        (".hidden", "hidden.request.json"),
        ("Ünïcödé Ñame", "unicode-name.request.json"),
        ("collection", "collection.request.json"),
        ("a/b\\c:d", "a-b-c-d.request.json"),
        (String(repeating: "x", count: 200), String(repeating: "x", count: 64) + ".request.json"),
    ])
    func safeFileName(name: String, expected: String) async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let entry = try await store.save(RequestDocument(name: name, http: HTTPRequest(url: "http://x/")))
            #expect(entry.relativePath == expected)
            #expect(try await CollectionStore.open(at: root).snapshot.request(entry.id)?.document.name == name)
        }
    }

    @Test func namesDifferingOnlyInCaseGetDistinctFiles() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let first = try await store.save(RequestDocument(name: "List Users", http: HTTPRequest(url: "http://x/1")))
            let second = try await store.save(RequestDocument(name: "list users", http: HTTPRequest(url: "http://x/2")))
            #expect(first.relativePath != second.relativePath)
            #expect(try await CollectionStore.open(at: root).snapshot.requests.count == 2)
        }
    }

    @Test func creatingOverAnExistingDirectoryFails() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            try write("keep", "notes.txt", in: root)
            await #expect(throws: CollectionError.alreadyExists(path: root.path)) {
                _ = try await CollectionStore.create(at: root, name: "API")
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["notes.txt"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["api"])
        }
    }

    @Test func openingAFolderWithoutManifestFails() async throws {
        try await withTemporaryDirectory { directory in
            await #expect(throws: CollectionError.notACollection(path: directory.path)) {
                _ = try await CollectionStore.open(at: directory)
            }
        }
    }

    @Test func openingNeverDeletesHiddenFiles() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let entry = try await CollectionStore.create(at: root, name: "API").save(Self.listUsers)
            let committed = try Data(contentsOf: root.appendingPathComponent(entry.relativePath))
            // One looks like an interrupted Tavo save, one is the user's own file that happens to share the suffix.
            let leftover = ".list-users.request.json.\(UUID().uuidString).tavo-tmp"
            try write("{ half writ", leftover, in: root)
            try write("my notes", ".notes.tavo-tmp", in: root)

            let snapshot = try await CollectionStore.open(at: root).snapshot
            #expect(snapshot.request(Self.requestID)?.document == entry.document)
            #expect(snapshot.issues.isEmpty)
            #expect(try String(contentsOf: root.appendingPathComponent(".notes.tavo-tmp"), encoding: .utf8) == "my notes")
            #expect(try String(contentsOf: root.appendingPathComponent(leftover), encoding: .utf8) == "{ half writ")
            #expect(try Data(contentsOf: root.appendingPathComponent(entry.relativePath)) == committed)
        }
    }

    // MARK: Permissions

    @Test func newFilesAreReadableOnlyByTheOwner() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let entry = try await CollectionStore.create(at: root, name: "API").save(Self.listUsers)
            #expect(try permissions(of: root.appendingPathComponent("collection.json")) == 0o600)
            #expect(try permissions(of: root.appendingPathComponent(entry.relativePath)) == 0o600)
        }
    }

    @Test("Saving keeps the replaced file's permissions", arguments: [0o600, 0o640, 0o644] as [Int16])
    func replacementKeepsPermissions(mode: Int16) async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let entry = try await store.save(Self.listUsers)
            let file = root.appendingPathComponent(entry.relativePath)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)

            var edited = Self.listUsers
            edited.http.headers.append(KeyValue(name: "Authorization", value: "Bearer kept-on-purpose"))
            try await store.save(edited, allowingSensitiveValues: true)

            #expect(try String(contentsOf: file, encoding: .utf8).contains("kept-on-purpose"))
            #expect(try permissions(of: file) == mode)
        }
    }
}

func write(_ contents: String, _ relativePath: String, in root: URL) throws {
    let url = root.appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try contents.write(to: url, atomically: false, encoding: .utf8)
}

private func permissions(of url: URL) throws -> Int16 {
    try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber).int16Value & 0o777
}
