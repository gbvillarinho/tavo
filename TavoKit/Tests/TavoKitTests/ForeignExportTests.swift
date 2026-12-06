import Foundation
import Testing
@testable import TavoKit
import TavoTestSupport

@Suite("Foreign export")
struct ForeignExportTests {
    func plan(_ fixture: ExportFixture, _ format: ExportFormat, scope: ExportScope = .collection, environments: EnvironmentInclusion? = nil) throws -> ExportPlan {
        try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: scope, environments: environments), format: format)
    }

    func json(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func file(_ plan: ExportPlan, suffix: String) throws -> Data {
        try #require(plan.artifact.files.first { $0.path.hasSuffix(suffix) }).data
    }

    func codes(_ plan: ExportPlan) -> Set<String> { Set(plan.findings.map(\.code)) }

    // MARK: Postman

    @Test func postmanKeepsHierarchyOrderIdsAndRows() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try plan(fixture, .postman)
            #expect(plan.artifact.layout == .directory)
            #expect(plan.artifact.files.map(\.path) == ["Shop.postman_collection.json", "Dev.postman_environment.json", "Prod.postman_environment.json"])
            let collection = try json(try file(plan, suffix: ".postman_collection.json"))
            let info = try #require(collection["info"] as? [String: Any])
            #expect(info["_postman_id"] as? String == fixture.collectionID.uuidString.lowercased())
            #expect(info["schema"] as? String == "https://schema.getpostman.com/json/collection/v2.1.0/collection.json")

            // Mixed folder/request order with the tie resolved by name, as Tavo shows it.
            let items = try #require(collection["item"] as? [[String: Any]])
            #expect(items.map { $0["name"] as? String } == ["Zeta", "Admin", "Health", "Users"])
            #expect(items.map { $0["id"] as? String } == [fixture.zeta, fixture.admin, fixture.health, fixture.users].map { $0.uuidString.lowercased() })

            // Explicit "none" becomes noauth; inherit is the absence of auth.
            #expect((items[2]["request"] as? [String: Any])?["auth"] as? [String: String] == ["type": "noauth"])
            #expect((items[0]["request"] as? [String: Any])?["auth"] == nil)
            #expect(items[3]["auth"] as? [String: String] == ["type": "noauth"])
            #expect(collection["auth"] as? [String: String] == ["type": "noauth"])

            let users = try #require(items[3]["item"] as? [[String: Any]])
            let getUser = try #require(users.first?["request"] as? [String: Any])
            let headers = try #require(getUser["header"] as? [[String: Any]])
            #expect(headers.map { $0["key"] as? String } == ["Authorization", "Accept", "X-Trace", "X-Off"])
            #expect(headers[2]["value"] as? String == "{{$guid}}")
            #expect(headers[3]["disabled"] as? Bool == true)
            let url = try #require(getUser["url"] as? [String: Any])
            #expect(url["raw"] as? String == "{{base}}/users/{{user-id}}?fields=id,name&tag=a&tag=")
            #expect(url["host"] as? [String] == ["{{base}}"])
            #expect(url["path"] as? [String] == ["users", "{{user-id}}"])
            let query = try #require(url["query"] as? [[String: Any]])
            #expect(query.map { $0["key"] as? String } == ["fields", "tag", "tag", "debug"])
            #expect(query[3]["disabled"] as? Bool == true)

            let admin = try #require(items[1]["item"] as? [[String: Any]])
            #expect((admin.first?["request"] as? [String: Any])?["method"] as? String == "purge")

            // Variables: the shadowed duplicate is left out; the disabled one stays disabled; the secret has no value.
            let variables = try #require(collection["variable"] as? [[String: Any]])
            #expect(variables.map { $0["key"] as? String } == ["base", "token", "empty", "legacy", "user-id"])
            #expect(variables[1]["value"] as? String == "")
            #expect(variables[3]["disabled"] as? Bool == true)
            #expect(variables[0]["description"] as? String == "API root")

            let dev = try json(try file(plan, suffix: "Dev.postman_environment.json"))
            #expect(dev["_postman_variable_scope"] as? String == "environment")
            #expect(dev["_postman_exported_at"] == nil && dev["_postman_exported_using"] == nil, "no fabricated producer claims")
            let values = try #require(dev["values"] as? [[String: Any]])
            #expect(values.map { $0["type"] as? String } == ["default", "secret", "default"])
            #expect(values[1]["value"] as? String == "")

            #expect(codes(plan).isSuperset(of: ["duplicate-variable", "secret-unset", "dynamic-value", "method-spelling", "path-interpolation",
                                                 "description-dropped", "confirm-before-sending", "environment-order", "json-interpolation",
                                                 "literal-template-syntax"]))
            #expect(!plan.blockers(allowLossy: false).isEmpty && plan.blockers(allowLossy: true).isEmpty)
        }
    }

    @Test func postmanRequestAloneIsOneFile() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try plan(fixture, .postman, scope: .request(fixture.health))
            #expect(plan.artifact.layout == .file)
            #expect(plan.artifact.suggestedName == "Shop - Health.postman_collection.json")
            let url = try #require(((try json(plan.artifact.files[0].data)["item"] as? [[String: Any]])?.first?["request"] as? [String: Any])?["url"] as? [String: Any])
            #expect(url["protocol"] as? String == "https")
            #expect(url["host"] as? [String] == ["api", "example", "test"])
        }
    }

    // MARK: Insomnia

    @Test func insomniaBuildsOneResourceGraph() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try plan(fixture, .insomnia)
            #expect(plan.artifact.layout == .file)
            let export = try json(plan.artifact.files[0].data)
            #expect(export["_type"] as? String == "export")
            #expect(export["__export_format"] as? Int == 4)
            #expect(export["__export_date"] == nil)
            let resources = try #require(export["resources"] as? [[String: Any]])
            let byID = Dictionary(uniqueKeysWithValues: resources.map { ($0["_id"] as! String, $0) })
            // Every parent exists, and the chain ends at the workspace.
            for resource in resources where resource["_type"] as? String != "workspace" {
                #expect(byID[resource["parentId"] as? String ?? ""] != nil, "\(resource["name"] ?? "")")
            }
            let hex = { (id: UUID) in id.uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
            let create = try #require(byID["req_" + hex(fixture.create)])
            #expect(create["parentId"] as? String == "fld_" + hex(fixture.deep))
            #expect(byID["fld_" + hex(fixture.deep)]?["parentId"] as? String == "fld_" + hex(fixture.users))
            // References go through `_`; names Nunjucks would misread use brackets; literal braces stay literal.
            #expect(byID["req_" + hex(fixture.getUser)]?["url"] as? String == "{{ _.base }}/users/{{ _['user-id'] }}")
            #expect((create["body"] as? [String: Any])?["text"] as? String == #"{"name": "{{ _.name }}{% raw %}", "literal": "{{kept}}"}{% endraw %}"#)

            // Siblings sort by metaSortKey in Tavo order, folders and requests together.
            let root = resources.filter { $0["parentId"] as? String == "wrk_" + hex(fixture.collectionID) && ["request", "request_group"].contains($0["_type"] as? String) }
                .sorted { ($0["metaSortKey"] as! Int) < ($1["metaSortKey"] as! Int) }
            #expect(root.map { $0["name"] as? String } == ["Zeta", "Admin", "Health", "Users"])

            // Base environment holds the collection variables (no disabled or shadowed ones); sub-environments hang below it.
            let base = try #require(byID["env_" + hex(fixture.collectionID)])
            #expect(((base["dataPropertyOrder"] as? [String: Any])?["&"] as? [String]) == ["base", "token", "empty", "user-id"])
            #expect(byID["env_" + hex(fixture.dev)]?["parentId"] as? String == base["_id"] as? String)
            #expect(codes(plan).isSuperset(of: ["disabled-variable", "duplicate-variable", "variable-name", "secret-unset"]))
        }
    }

    @Test func insomniaRefusesTextItCantKeepLiteral() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            try fixture.put(RequestDocument(id: fixture.zeta, name: "Zeta", order: 512, http: HTTPRequest(
                method: "POST", url: "{{base}}/z", body: .text("{% raw %}{{x}}{% endraw %}", contentType: "text/plain"))), "zeta.request.json")
            let plan = try plan(fixture, .insomnia, scope: .request(fixture.zeta))
            #expect(plan.blockers(allowLossy: true).contains { $0.code == "literal-template-syntax" && $0.severity == .fatal })
        }
    }

    @Test func environmentsAloneImportAsAWorkspaceInInsomnia() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try plan(fixture, .insomnia, scope: .environments([fixture.prod]))
            let resources = try #require(try json(plan.artifact.files[0].data)["resources"] as? [[String: Any]])
            #expect(resources.map { $0["_type"] as? String } == ["workspace", "environment", "environment"])
            #expect(((resources[1]["data"] as? [String: Any]) ?? ["x": 1]).isEmpty, "collection variables are not part of an environment export")
            #expect(codes(plan).contains("imports-as-collection"))
        }
    }

    // MARK: Bruno

    @Test func brunoWritesTheOpenCollectionLayout() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try plan(fixture, .bruno)
            #expect(plan.artifact.files.map(\.path) == [
                "opencollection.yml", "zeta.yml", "admin/folder.yml", "admin/purge.yml", "health.yml",
                "users/folder.yml", "users/get-user.yml", "users/deep/folder.yml", "users/deep/create.yml",
                "environments/Dev.yml", "environments/Prod.yml",
            ])
            let text = { (path: String) in String(decoding: try self.file(plan, suffix: path), as: UTF8.self) }
            #expect(try text("users/folder.yml") == "info:\n  name: \"Users\"\n  type: \"folder\"\n  seq: 2\n")
            #expect(try text("admin/folder.yml").hasSuffix("request:\n  auth: \"inherit\"\n"))
            #expect(try text("users/deep/create.yml").contains(#"data: "{\"name\": \"{{name}}\", \"literal\": \"{{kept}}\"}""#))
            #expect(try text("environments/Dev.yml").contains("- name: \"token\"\n    secret: true\n    description: \"Personal token\""))
            // Folders and requests are ordered separately in Bruno: Zeta comes before folders in Tavo.
            #expect(codes(plan).isSuperset(of: ["mixed-order", "literal-template-syntax", "dynamic-value"]))
        }
    }

    @Test func brunoEnvironmentNamesComeFromFileNames() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            try fixture.put(EnvironmentDocument(id: fixture.prod, name: "Prod/EU", order: 2048), "environments/prod.env.json")
            let plan = try plan(fixture, .bruno, scope: .environments([fixture.dev, fixture.prod]))
            #expect(plan.artifact.files.map(\.path) == ["environments/Dev.yml", "environments/Prod-EU.yml"])
            #expect(plan.findings.contains { $0.code == "environment-name" && $0.entity.id == fixture.prod })
        }
    }

    @Test func yamlScalarsNeverChangeTheDocumentStructure() {
        let value = ExportValue.object([
            ("k", .string("line\nbreak \"quoted\" \\ tab\t # not a comment: - [x] {y} & *z")),
            ("weird key", .array([.string("\u{7}bell \u{85}nel \u{2028}ls \u{FEFF}bom é 🙂"), .int(3), .bool(false), .null])),
            ("empty", .array([])),
            ("nested", .array([.object([("a", .object([("b", .string("c"))])), ("d", .array([.string("e")]))])])),
        ])
        #expect(String(decoding: value.yaml, as: UTF8.self) == #"""
            k: "line\nbreak \"quoted\" \\ tab\t # not a comment: - [x] {y} & *z"
            "weird key":
              - "\x07bell \x85nel \u2028ls \uFEFFbom é 🙂"
              - 3
              - false
              - null
            empty: []
            nested:
              - a:
                  b: "c"
                d:
                  - "e"

            """#)
    }

    /// Bruno 4.4.0's own reader, run with Node when `TAVO_BRUNO_READER` points at the folder prepared by
    /// `scripts/interop/bruno-reader.sh`. Skipped otherwise: the reader comes from the owner's Bruno.app.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TAVO_BRUNO_READER"] != nil))
    func brunoReaderParsesTheExport() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try plan(fixture, .bruno)
            let output = try ExportPublisher.publish(plan, to: directory.appendingPathComponent("bruno"), allowLossy: true)
            let reader = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TAVO_BRUNO_READER"]!)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["node", reader.appendingPathComponent("bruno-parse.js").path, reader.path, output.path]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            let parsed = try json(data)

            let requests = try #require(parsed["requests"] as? [String: [String: Any]])
            let getUser = try #require(requests["users/get-user.yml"]?["request"] as? [String: Any])
            #expect(requests["users/get-user.yml"]?["name"] as? String == "Get user")
            #expect(getUser["url"] as? String == "{{base}}/users/{{user-id}}?fields=id,name&tag=a&tag=")
            #expect((getUser["auth"] as? [String: Any])?["mode"] as? String == "inherit")
            let headers = try #require(getUser["headers"] as? [[String: Any]])
            #expect(headers.map { $0["enabled"] as? Bool } == [true, true, true, false])
            let params = try #require(getUser["params"] as? [[String: Any]])
            #expect(params.map { $0["enabled"] as? Bool } == [true, true, true, false])
            let health = try #require(requests["health.yml"]?["request"] as? [String: Any])
            #expect((health["auth"] as? [String: Any])?["mode"] as? String == "none")
            let create = try #require(requests["users/deep/create.yml"]?["request"] as? [String: Any])
            #expect((create["body"] as? [String: Any])?["mode"] as? String == "json")

            let folders = try #require(parsed["folders"] as? [String: [String: Any]])
            #expect((folders["users/folder.yml"]?["meta"] as? [String: Any])?["seq"] as? Int == 2)
            #expect(((folders["users/folder.yml"]?["request"] as? [String: Any])?["auth"] as? [String: Any])?["mode"] as? String == "none")
            #expect(((folders["admin/folder.yml"]?["request"] as? [String: Any])?["auth"] as? [String: Any])?["mode"] as? String == "inherit")

            let environments = try #require(parsed["environments"] as? [String: [String: Any]])
            let dev = try #require(environments["environments/Dev.yml"]?["variables"] as? [[String: Any]])
            #expect(dev.map { $0["name"] as? String } == ["base", "token", "name"])
            #expect(dev.map { $0["secret"] as? Bool } == [false, true, false])
            let collection = try #require(((parsed["collection"] as? [String: Any])?["collectionRoot"] as? [String: Any])?["request"] as? [String: Any])
            let variables = try #require((collection["vars"] as? [String: Any])?["req"] as? [[String: Any]])
            #expect(variables.map { $0["name"] as? String } == ["base", "token", "empty", "legacy", "user-id"])
            #expect(variables.map { $0["enabled"] as? Bool } == [true, true, true, false, true])
        }
    }
}
