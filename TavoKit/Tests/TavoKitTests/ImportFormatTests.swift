import Foundation
import Testing
import TavoKit
import TavoTestSupport

/// Each supported format, read from fixtures written by the other application (Bruno's own serializer) or
/// authored from the format's documentation. Expectations come from what the source application sends.
struct ImportFormatTests {
    func plan(_ name: String, credentials: ImportCredentials = .secrets) throws -> ImportPlan {
        try Importer.plan(.url(TestResources.url("import/\(name)")), options: ImportOptions(credentials: credentials))
    }

    // MARK: Postman

    @Test func postmanCollectionKeepsHierarchyOrderRowsAndVariables() throws {
        let plan = try plan("postman-v2.1.postman_collection.json")
        #expect(plan.format == .postman)
        #expect(plan.formatTitle == "Postman Collection v2.1.0")
        #expect(plan.content.manifest.name == "Fixture Store")
        #expect(plan.content.manifest.description == "Store API used by the import tests.")
        #expect(plan.content.nodes.map(\.title) == ["Catalog", "Create item", "Login", "Upload", "Search"])

        let catalog = try #require(plan.content.nodes.first?.children)
        #expect(catalog.map(\.title) == ["List items", "Nested"])
        let list = try #require(plan.request("List items"))
        #expect(list.description == "Returns a page of items.")
        #expect(list.http.url == "{{baseUrl}}/items")
        #expect(list.http.query == [KeyValue(name: "page", value: "2"), KeyValue(name: "tag", value: "a"), KeyValue(name: "tag", value: "b"),
                                    KeyValue(name: "draft", value: "true", enabled: false)])
        // The collection's API key auth is inherited and becomes a header after the request's own.
        #expect(list.http.headers == [KeyValue(name: "Accept", value: "application/json"), KeyValue(name: "X-Tag", value: "one"),
                                      KeyValue(name: "X-Tag", value: "two"), KeyValue(name: "X-Debug", value: "1", enabled: false),
                                      KeyValue(name: "X-Api-Key", value: "{{apiKey}}")])

        // Path variables are written into the URL, as Postman sends them.
        #expect(plan.request("Get item")?.http.url == "{{baseUrl}}/items/{{itemId}}")

        let create = try #require(plan.request("Create item"))
        #expect(create.http.method == "POST")
        #expect(create.http.headers.contains(KeyValue(name: "Authorization", value: "Bearer {{token}}")))
        #expect(create.http.body == .text("{\n  \"name\": \"Lamp\",\n  \"id\": \"{{$uuid}}\",\n  \"at\": {{$timestamp}}\n}", contentType: "application/json"))

        let login = try #require(plan.request("Login"))
        #expect(login.auth == .none)
        #expect(login.http.body == .text("user=ada+lovelace", contentType: "application/x-www-form-urlencoded"))

        let search = try #require(plan.request("Search"))
        #expect(search.http.body == .text("{\n  \"query\": \"query { items { id } }\",\n  \"variables\": {\"n\": 1}\n}", contentType: "application/json"))

        let variables = plan.content.manifest.variables
        #expect(variables.map(\.name).prefix(5) == ["baseUrl", "itemId", "apiKey", "old", "token"])
        #expect(variables.first { $0.name == "old" }?.enabled == false)
        // Postman's secret type becomes a Tavo secret; its value is held for the Keychain only.
        let token = try #require(variables.first { $0.name == "token" })
        #expect(token.isSecret)
        #expect(plan.secretValues[token.id] == "fixture-token-value-not-real")

        let codes = Set(plan.findings.map(\.code))
        #expect(codes.isSuperset(of: ["scripts", "saved-responses", "body-unsupported", "auth-unsupported", "form-disabled-field"]))
        #expect(plan.findings.contains { $0.code == "body-unsupported" && $0.entity.name == "Upload" })
    }

    @Test func postmanV20ReadsObjectAuthAndLegacyShapes() throws {
        let plan = try plan("postman-v2.0.postman_collection.json", credentials: .plainText)
        #expect(plan.formatTitle == "Postman Collection v2.0.0")
        let me = try #require(plan.request("Who am I"))
        #expect(me.http.url == "https://legacy.example.test/me")
        #expect(me.http.query == [KeyValue(name: "verbose", value: "1")])
        #expect(me.http.headers == [KeyValue(name: "Accept", value: "application/json"), KeyValue(name: "X-Trace", value: "on"),
                                    KeyValue(name: "Authorization", value: "Basic " + Data("fixture-user:fixture-pass".utf8).base64EncodedString())])
        let ping = try #require(plan.request("Short form"))
        #expect(ping.http.method == "GET" && ping.http.url == "https://legacy.example.test/ping")
    }

    @Test func postmanEnvironmentBecomesOneEnvironmentWithSecrets() throws {
        let plan = try plan("staging.postman_environment.json")
        #expect(plan.format == .postmanEnvironment)
        let environment = try #require(plan.content.environments.first)
        #expect(environment.name == "Staging")
        #expect(environment.variables.map(\.name) == ["baseUrl", "token", "unused"])
        #expect(environment.variables[2].enabled == false)
        #expect(environment.variables[1].isSecret)
        #expect(plan.secretValues[environment.variables[1].id] == "fixture-staging-token")
        #expect(plan.content.nodes.isEmpty)
    }

    // MARK: Bruno

    @Test(arguments: ["bruno-bru", "bruno-yml"])
    func brunoCollectionInBothLayouts(_ fixture: String) throws {
        let plan = try plan(fixture)
        #expect(plan.format == .bruno)
        #expect(plan.content.manifest.name == "Fixture Shop")
        #expect(plan.content.manifest.description == "Collection docs.")
        // Bruno lists folders first, then requests, each by seq.
        #expect(plan.content.nodes.map(\.title) == ["Users", "List products", "Create product"])
        #expect(plan.content.nodes[0].children.map(\.title) == ["Admin", "Get user", "Login"])
        #expect(plan.content.nodes[0].children[0].children.map(\.title) == ["Upload avatar", "Notes"])

        let list = try #require(plan.request("List products"))
        #expect(list.description == "Lists every product.")
        #expect(list.http.url == "{{baseUrl}}/products")
        #expect(list.http.query == [KeyValue(name: "page", value: "1"), KeyValue(name: "tag", value: "a"), KeyValue(name: "tag", value: "b"),
                                    KeyValue(name: "debug", value: "true", enabled: false)])
        // Collection header first, then the request's own; the collection bearer auth is inherited.
        #expect(list.http.headers == [KeyValue(name: "X-Client", value: "fixture"), KeyValue(name: "Accept", value: "application/json"),
                                      KeyValue(name: "X-Dup", value: "one"), KeyValue(name: "X-Dup", value: "two"),
                                      KeyValue(name: "X-Disabled", value: "off", enabled: false), KeyValue(name: "Authorization", value: "Bearer {{token}}")])

        let create = try #require(plan.request("Create product"))
        #expect(create.auth == .none)
        #expect(!create.http.headers.contains { $0.name == "Authorization" })
        #expect(create.http.body == .text("{\n  \"name\": \"Lamp\",\n  \"price\": {{price}}\n}", contentType: "application/json"))

        // The folder's basic auth holds a literal password: it becomes a secret, never written to a file.
        let getUser = try #require(plan.request("Get user"))
        #expect(getUser.http.url == "{{baseUrl}}/users/42")
        let authorization = try #require(getUser.http.headers.first { $0.name == "Authorization" })
        #expect(authorization.value.hasPrefix("Basic {{"))
        #expect(getUser.http.headers.first == KeyValue(name: "X-Client", value: "fixture"))
        #expect(getUser.http.headers.contains(KeyValue(name: "X-Folder", value: "users")))
        let secret = try #require(plan.content.manifest.variables.first { authorization.value == "Basic {{\($0.name)}}" })
        #expect(secret.isSecret && plan.secretValues[secret.id] == Data("admin:fixture-password-not-real".utf8).base64EncodedString())

        let login = try #require(plan.request("Login"))
        #expect(login.http.body == .text("user=ada", contentType: "application/x-www-form-urlencoded"))
        #expect(login.http.headers.contains { $0.name == "X-Api-Key" && $0.value.hasPrefix("{{") })

        let notes = try #require(plan.request("Notes"))
        #expect(notes.http.method == "PATCH")
        #expect(notes.http.body == .text("line one\nline two", contentType: "text/plain"))

        let collectionVariables = plan.content.manifest.variables.filter { !$0.isSecret }
        #expect(collectionVariables.map(\.name) == ["baseUrl", "legacyUrl"])
        #expect(collectionVariables[1].enabled == false)
        #expect(plan.content.environments.map(\.name) == ["Local", "Production"])
        let local = plan.content.environments[0]
        #expect(local.variables.map(\.name) == ["baseUrl", "debug", "token"])
        #expect(local.variables[1].enabled == false)
        #expect(local.variables[2].isSecret && plan.secretValues[local.variables[2].id] == nil)

        let codes = plan.findings.map { "\($0.code)|\($0.entity.name)" }
        #expect(codes.contains("scripts|Create product"))
        #expect(codes.contains("auth-unsupported|Upload avatar"))
        #expect(codes.contains("body-unsupported|Upload avatar"))
        #expect(codes.contains("inherited-headers|Users"))
    }

    // MARK: Insomnia

    @Test func insomniaV4() throws {
        let plan = try plan("insomnia-v4.json")
        #expect(plan.format == .insomnia)
        #expect(plan.content.manifest.name == "Fixture Insomnia")
        #expect(plan.content.manifest.description == "Workspace docs")
        // metaSortKey order, folders and requests mixed.
        #expect(plan.content.nodes.map(\.title) == ["Users", "Create user", "Chained"])
        #expect(plan.content.nodes[0].children.map(\.title) == ["Get user", "Search"])

        let get = try #require(plan.request("Get user"))
        #expect(get.description == "Reads one user.")
        #expect(get.http.url == "{{base}}/users/{{userId}}")
        #expect(get.http.query == [KeyValue(name: "expand", value: "roles"), KeyValue(name: "debug", value: "1", enabled: false)])
        // The folder's basic auth uses variables, which Tavo can't encode: reported, not guessed.
        #expect(!get.http.headers.contains { $0.name == "Authorization" })
        #expect(plan.findings.contains { $0.code == "auth-unsupported" && $0.entity.name == "Get user" })

        let create = try #require(plan.request("Create user"))
        #expect(create.http.body == .text(#"{"id": "{{$uuid}}", "at": "{{$isoTimestamp}}", "name": "{{name}}"}"#, contentType: "application/json"))
        #expect(create.http.headers.contains(KeyValue(name: "Authorization", value: "Bearer {{token}}")))

        let search = try #require(plan.request("Search"))
        #expect(search.http.body == .text("q=ada", contentType: "application/x-www-form-urlencoded"))
        #expect(search.http.headers.contains(KeyValue(name: "X-Key", value: "{{apiKey}}")))

        let chained = try #require(plan.request("Chained"))
        #expect(chained.http.headers.first?.value.hasPrefix("{%") == true)
        #expect(plan.findings.contains { $0.code == "template-tag" && $0.entity.name == "Chained" })

        #expect(plan.content.manifest.variables.map(\.name) == ["base", "name", "nested.host"])
        let dev = try #require(plan.content.environments.first)
        #expect(dev.name == "Dev")
        #expect(dev.variables.map(\.name) == ["userId", "token"])
        #expect(dev.variables[1].isSecret)
        #expect(plan.findings.contains { $0.code == "folder-variables" && $0.entity.name == "Users" })
        #expect(plan.findings.contains { $0.code == "scripts" && $0.entity.name == "Create user" })
    }

    @Test func insomniaV5() throws {
        let plan = try plan("insomnia-v5.yaml")
        #expect(plan.format == .insomnia)
        #expect(plan.content.manifest.name == "Fixture Insomnia v5")
        #expect(plan.content.nodes.map(\.title) == ["Accounts", "Add note"])
        let get = try #require(plan.request("Get account"))
        #expect(get.description == "Reads one account.")
        #expect(get.http.url == "{{base}}/accounts/{{accountId}}")
        #expect(get.http.query == [KeyValue(name: "fields", value: "name,email"), KeyValue(name: "trace", value: "1", enabled: false)])
        #expect(get.http.headers == [KeyValue(name: "X-Area", value: "accounts"), KeyValue(name: "Accept", value: "application/json"),
                                     KeyValue(name: "Authorization", value: "Bearer {{token}}")])
        let note = try #require(plan.request("Add note"))
        #expect(note.http.body == .text("first line\nsecond {{literal}} braces \\{{kept}}", contentType: "text/plain"))
        #expect(plan.content.manifest.variables.map(\.name) == ["base", "accountId"])
        let production = try #require(plan.content.environments.first)
        #expect(production.name == "Production")
        #expect(production.variables.first { $0.name == "token" }?.isSecret == true)
        #expect(plan.findings.contains { $0.code == "scripts" && $0.entity.name == "Add note" })
    }

    // MARK: OpenAPI

    @Test func openAPI30Yaml() throws {
        let plan = try plan("petstore-openapi-3.0.yaml")
        #expect(plan.format == .openAPI)
        #expect(plan.formatTitle == "OpenAPI 3.0.0")
        #expect(plan.content.manifest.name == "Swagger Petstore")
        #expect(plan.content.manifest.description == "A sample API that uses a petstore as an example to demonstrate features of the OpenAPI specification.")
        #expect(plan.content.nodes.map(\.title) == ["pets", "health"])
        #expect(plan.content.nodes[0].children.map(\.title) == ["List all pets", "Create a pet", "Info for a specific pet"])

        let list = try #require(plan.request("List all pets"))
        #expect(list.http.url == "{{baseUrl}}/pets")
        #expect(list.http.query == [KeyValue(name: "limit", value: "", enabled: false)])
        #expect(list.http.headers == [KeyValue(name: "X-Request-ID", value: "abc-123"), KeyValue(name: "X-API-KEY", value: "{{api_key}}")])

        let create = try #require(plan.request("Create a pet"))
        #expect(create.http.headers == [KeyValue(name: "Authorization", value: "Bearer {{bearerauth}}")])
        #expect(create.http.body == .text("{\n  \"id\": 10,\n  \"name\": \"Rex\",\n  \"tag\": \"dog\"\n}", contentType: "application/json"))

        #expect(plan.request("Info for a specific pet")?.http.url == "{{baseUrl}}/pets/{{petId}}")
        #expect(plan.request("health")?.http.headers.isEmpty == true)

        let variables = plan.content.manifest.variables
        #expect(variables.first { $0.name == "baseUrl" }?.literal == "http://petstore.swagger.io/v1")
        #expect(variables.first { $0.name == "petId" }?.literal == "42")
        #expect(variables.first { $0.name == "api_key" }?.isSecret == true)
        #expect(variables.first { $0.name == "bearerauth" }?.isSecret == true)
        #expect(plan.content.environments.map(\.name) == ["Production", "Sandbox"])
        #expect(plan.content.environments[1].variables.first?.literal == "https://sandbox.petstore.test/v1")
    }

    @Test func swagger20() throws {
        let plan = try plan("petstore-swagger-2.0.json")
        #expect(plan.formatTitle == "Swagger 2.0")
        #expect(plan.content.manifest.variables.first?.literal == "https://petstore.swagger.test/v2")
        let add = try #require(plan.request("Add a new pet"))
        #expect(add.http.body == .text("{\n  \"name\": \"doggie\",\n  \"photoUrls\": []\n}", contentType: "application/json"))
        #expect(add.http.headers == [KeyValue(name: "Authorization", value: "Bearer {{petstore_auth}}")])
        let login = try #require(plan.request("Logs user into the system"))
        #expect(login.http.query == [KeyValue(name: "username", value: "", enabled: true), KeyValue(name: "remember", value: "false", enabled: true)])
        #expect(login.http.headers == [KeyValue(name: "Authorization", value: "Basic {{basic}}")])
        #expect(plan.request("uploads an image")?.http.url == "{{baseUrl}}/pet/{{petId}}/uploadImage")
        #expect(plan.findings.contains { $0.code == "auth-token" })
        #expect(plan.findings.contains { $0.code == "body-unsupported" && $0.entity.name == "uploads an image" })
    }

    // MARK: HAR, variables

    @Test func harEntriesBecomeLiteralRequests() throws {
        let plan = try plan("browser.har")
        #expect(plan.format == .har)
        #expect(plan.content.nodes.map(\.title) == ["GET shop.example.test/api/items", "POST shop.example.test/api/cart"])
        let items = try #require(plan.content.requests.first)
        #expect(items.http.url == "https://shop.example.test/api/items")
        // The recorded encoding is kept, which Tavo sends unchanged.
        #expect(items.http.query == [KeyValue(name: "q", value: "lamp%20shade"), KeyValue(name: "sort", value: "price"), KeyValue(name: "sort", value: "name")])
        #expect(items.http.headers.map(\.name) == ["accept", "cookie", "x-template"])
        // A recorded value is literal: `{{` is escaped so Tavo doesn't treat it as a reference.
        #expect(items.http.headers[2].value == "\\{{not-a-variable}}")
        #expect(items.http.headers[1].value.hasPrefix("{{"))
        let cart = plan.content.requests[1]
        #expect(cart.http.headers == [KeyValue(name: "Content-Type", value: "application/json")])
        #expect(cart.http.body == .text(#"{"item":7,"note":"\{{x}}"}"#, contentType: "application/json"))
    }

    @Test func envFileBecomesAnEnvironment() throws {
        let plan = try plan("local.env")
        #expect(plan.format == .variables)
        let environment = try #require(plan.content.environments.first)
        #expect(environment.name == "local")
        #expect(environment.variables.map(\.name) == ["BASE_URL", "API_TOKEN", "GREETING"])
        #expect(environment.variables[0].literal == "https://env.example.test")
        #expect(environment.variables[2].literal == "hello world")
        #expect(environment.variables[1].isSecret && plan.secretValues[environment.variables[1].id] == "fixture-env-token")
    }

    @Test func jsonVariablesFromText() throws {
        let plan = try Importer.plan(.text(#"{"host": "a.example.test", "retries": 3, "debug": true}"#, name: "Clipboard"))
        #expect(plan.format == .variables)
        #expect(plan.content.environments.first?.variables.map { "\($0.name)=\($0.literal ?? "")" } == ["debug=true", "host=a.example.test", "retries=3"])
    }
}

extension ImportedNode {
    var title: String {
        switch self {
        case .folder(let manifest, _): manifest.name
        case .request(let document): document.name
        }
    }

    var children: [ImportedNode] {
        if case .folder(_, let children) = self { return children }
        return []
    }
}

extension ImportPlan {
    func request(_ name: String) -> RequestDocument? {
        content.requests.first { $0.name == name }
    }
}
