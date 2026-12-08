package interchange_test

import (
	"context"
	"encoding/base64"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	. "github.com/gbvillarinho/tavo/internal/interchange"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

// Each supported format, read from fixtures written by the other application (Bruno's own serializer) or
// authored from the format's documentation. Expectations come from what the source application sends.

func fixtureImport(name string) string { return filepath.Join("..", "..", "testdata", "import", name) }

func planFrom(t *testing.T, source ImportSource, credentials ...string) *ImportPlan {
	t.Helper()
	var options ImportOptions
	if len(credentials) > 0 {
		options.Credentials = credentials[0]
	}
	plan, err := PlanImport(context.Background(), source, options)
	if err != nil {
		t.Fatal(err)
	}
	return plan
}

func importFixture(t *testing.T, name string, credentials ...string) *ImportPlan {
	t.Helper()
	return planFrom(t, ImportSource{Path: fixtureImport(name)}, credentials...)
}

func title(item storage.Item) string {
	if item.Folder != nil {
		return item.Folder.Name
	}
	return item.Request.Name
}

func titles(items []storage.Item) []string {
	var out []string
	for _, item := range items {
		out = append(out, title(item))
	}
	return out
}

func request(t *testing.T, plan *ImportPlan, name string) model.RequestDocument {
	t.Helper()
	for _, r := range plan.Content.Requests() {
		if r.Name == name {
			return r
		}
	}
	t.Fatalf("no request %q", name)
	return model.RequestDocument{}
}

func named(t *testing.T, bindings []model.VariableBinding, name string) model.VariableBinding {
	t.Helper()
	i := slices.IndexFunc(bindings, func(v model.VariableBinding) bool { return v.Name == name })
	if i < 0 {
		t.Fatalf("no variable %q in %+v", name, bindings)
	}
	return bindings[i]
}

func names(bindings []model.VariableBinding) []string {
	var out []string
	for _, v := range bindings {
		out = append(out, v.Name)
	}
	return out
}

func rows(rows ...model.KeyValue) []model.KeyValue { return rows }

var row, off = testsupport.Row, testsupport.Disabled

func text(content, contentType string) model.Body {
	return model.Body{Type: model.BodyText, Text: content, ContentType: contentType}
}

func finding(findings []Finding, code, entity string) bool {
	return has(findings, func(f Finding) bool { return f.Code == code && f.Entity.Name == entity })
}

func TestPostmanCollectionKeepsHierarchyOrderRowsAndVariables(t *testing.T) {
	plan := importFixture(t, "postman-v2.1.postman_collection.json")
	equal(t, plan.Format, ImportPostman)
	equal(t, plan.FormatTitle, "Postman Collection v2.1.0")
	equal(t, plan.Content.Manifest.Name, "Fixture Store")
	equal(t, plan.Content.Manifest.Description, "Store API used by the import tests.")
	equal(t, titles(plan.Content.Nodes), []string{"Catalog", "Create item", "Login", "Upload", "Search"})
	equal(t, titles(plan.Content.Nodes[0].Children), []string{"List items", "Nested"})

	list := request(t, plan, "List items")
	equal(t, list.Description, "Returns a page of items.")
	equal(t, list.HTTP.URL, "{{baseUrl}}/items")
	equal(t, list.HTTP.Query, rows(row("page", "2"), row("tag", "a"), row("tag", "b"), off("draft", "true")))
	// The collection's API key auth is inherited and becomes a header after the request's own.
	equal(t, list.HTTP.Headers, rows(row("Accept", "application/json"), row("X-Tag", "one"), row("X-Tag", "two"),
		off("X-Debug", "1"), row("X-Api-Key", "{{apiKey}}")))

	// Path variables are written into the URL, as Postman sends them.
	equal(t, request(t, plan, "Get item").HTTP.URL, "{{baseUrl}}/items/{{itemId}}")

	create := request(t, plan, "Create item")
	equal(t, create.HTTP.Method, "POST")
	if !slices.Contains(create.HTTP.Headers, row("Authorization", "Bearer {{token}}")) {
		t.Errorf("headers: %v", create.HTTP.Headers)
	}
	equal(t, create.HTTP.Body, text("{\n  \"name\": \"Lamp\",\n  \"id\": \"{{$uuid}}\",\n  \"at\": {{$timestamp}}\n}", "application/json"))

	login := request(t, plan, "Login")
	equal(t, login.Auth.Type, model.AuthNone)
	equal(t, login.HTTP.Body, text("user=ada+lovelace", "application/x-www-form-urlencoded"))
	equal(t, request(t, plan, "Search").HTTP.Body,
		text("{\n  \"query\": \"query { items { id } }\",\n  \"variables\": {\"n\": 1}\n}", "application/json"))

	variables := plan.Content.Manifest.Variables
	equal(t, names(variables)[:5], []string{"baseUrl", "itemId", "apiKey", "old", "token"})
	equal(t, named(t, variables, "old").Enabled, false)
	// Postman's secret type becomes a Tavo secret; its value is held for the credential store only.
	token := named(t, variables, "token")
	if !token.Secret || token.Value != "" || plan.SecretValues[token.ID] != "fixture-token-value-not-real" {
		t.Errorf("token: %+v", token)
	}
	for _, code := range []string{"scripts", "saved-responses", "body-unsupported", "auth-unsupported", "form-disabled-field"} {
		if !hasCode(plan.Findings, code) {
			t.Errorf("no %q finding", code)
		}
	}
	if !finding(plan.Findings, "body-unsupported", "Upload") {
		t.Errorf("findings: %v", plan.Findings)
	}
}

func TestPostmanV20ReadsObjectAuthAndLegacyShapes(t *testing.T) {
	plan := importFixture(t, "postman-v2.0.postman_collection.json", CredentialsPlainText)
	equal(t, plan.FormatTitle, "Postman Collection v2.0.0")
	me := request(t, plan, "Who am I")
	equal(t, me.HTTP.URL, "https://legacy.example.test/me")
	equal(t, me.HTTP.Query, rows(row("verbose", "1")))
	equal(t, me.HTTP.Headers, rows(row("Accept", "application/json"), row("X-Trace", "on"),
		row("Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte("fixture-user:fixture-pass")))))
	ping := request(t, plan, "Short form")
	equal(t, ping.HTTP.Method, "GET")
	equal(t, ping.HTTP.URL, "https://legacy.example.test/ping")
}

func TestPostmanEnvironmentBecomesOneEnvironmentWithSecrets(t *testing.T) {
	plan := importFixture(t, "staging.postman_environment.json")
	equal(t, plan.Format, ImportPostmanEnvironment)
	environment := plan.Content.Environments[0]
	equal(t, environment.Name, "Staging")
	equal(t, names(environment.Variables), []string{"baseUrl", "token", "unused"})
	equal(t, environment.Variables[2].Enabled, false)
	equal(t, environment.Variables[1].Secret, true)
	equal(t, plan.SecretValues[environment.Variables[1].ID], "fixture-staging-token")
	equal(t, len(plan.Content.Nodes), 0)
}

func TestBrunoCollectionInBothLayouts(t *testing.T) {
	for _, fixture := range []string{"bruno-bru", "bruno-yml"} {
		t.Run(fixture, func(t *testing.T) {
			plan := importFixture(t, fixture)
			equal(t, plan.Format, ImportBruno)
			equal(t, plan.Content.Manifest.Name, "Fixture Shop")
			equal(t, plan.Content.Manifest.Description, "Collection docs.")
			// Bruno lists folders first, then requests, each by seq.
			equal(t, titles(plan.Content.Nodes), []string{"Users", "List products", "Create product"})
			users := plan.Content.Nodes[0]
			equal(t, titles(users.Children), []string{"Admin", "Get user", "Login"})
			equal(t, titles(users.Children[0].Children), []string{"Upload avatar", "Notes"})

			list := request(t, plan, "List products")
			equal(t, list.Description, "Lists every product.")
			equal(t, list.HTTP.URL, "{{baseUrl}}/products")
			equal(t, list.HTTP.Query, rows(row("page", "1"), row("tag", "a"), row("tag", "b"), off("debug", "true")))
			// Collection header first, then the request's own; the collection bearer auth is inherited.
			equal(t, list.HTTP.Headers, rows(row("X-Client", "fixture"), row("Accept", "application/json"), row("X-Dup", "one"),
				row("X-Dup", "two"), off("X-Disabled", "off"), row("Authorization", "Bearer {{token}}")))

			create := request(t, plan, "Create product")
			equal(t, create.Auth.Type, model.AuthNone)
			if slices.ContainsFunc(create.HTTP.Headers, func(h model.KeyValue) bool { return h.Name == "Authorization" }) {
				t.Errorf("headers: %v", create.HTTP.Headers)
			}
			equal(t, create.HTTP.Body, text("{\n  \"name\": \"Lamp\",\n  \"price\": {{price}}\n}", "application/json"))

			// The folder's basic auth holds a literal password: it becomes a secret, never written to a file.
			getUser := request(t, plan, "Get user")
			equal(t, getUser.HTTP.URL, "{{baseUrl}}/users/42")
			i := slices.IndexFunc(getUser.HTTP.Headers, func(h model.KeyValue) bool { return h.Name == "Authorization" })
			if i < 0 || !strings.HasPrefix(getUser.HTTP.Headers[i].Value, "Basic {{") {
				t.Fatalf("headers: %v", getUser.HTTP.Headers)
			}
			authorization := getUser.HTTP.Headers[i].Value
			equal(t, getUser.HTTP.Headers[0], row("X-Client", "fixture"))
			if !slices.Contains(getUser.HTTP.Headers, row("X-Folder", "users")) {
				t.Errorf("headers: %v", getUser.HTTP.Headers)
			}
			variables := plan.Content.Manifest.Variables
			secret := variables[slices.IndexFunc(variables, func(v model.VariableBinding) bool { return authorization == "Basic {{"+v.Name+"}}" })]
			equal(t, secret.Secret, true)
			equal(t, plan.SecretValues[secret.ID], base64.StdEncoding.EncodeToString([]byte("admin:fixture-password-not-real")))

			login := request(t, plan, "Login")
			equal(t, login.HTTP.Body, text("user=ada", "application/x-www-form-urlencoded"))
			if !slices.ContainsFunc(login.HTTP.Headers, func(h model.KeyValue) bool { return h.Name == "X-Api-Key" && strings.HasPrefix(h.Value, "{{") }) {
				t.Errorf("headers: %v", login.HTTP.Headers)
			}

			notes := request(t, plan, "Notes")
			equal(t, notes.HTTP.Method, "PATCH")
			equal(t, notes.HTTP.Body, text("line one\nline two", "text/plain"))

			plain := slices.DeleteFunc(slices.Clone(variables), func(v model.VariableBinding) bool { return v.Secret })
			equal(t, names(plain), []string{"baseUrl", "legacyUrl"})
			equal(t, plain[1].Enabled, false)
			equal(t, []string{plan.Content.Environments[0].Name, plan.Content.Environments[1].Name}, []string{"Local", "Production"})
			local := plan.Content.Environments[0]
			equal(t, names(local.Variables), []string{"baseUrl", "debug", "token"})
			equal(t, local.Variables[1].Enabled, false)
			equal(t, local.Variables[2].Secret, true)
			if _, ok := plan.SecretValues[local.Variables[2].ID]; ok {
				t.Errorf("a secret without a value in the file has none")
			}

			for code, entity := range map[string]string{"scripts": "Create product", "auth-unsupported": "Upload avatar",
				"body-unsupported": "Upload avatar", "inherited-headers": "Users"} {
				if !finding(plan.Findings, code, entity) {
					t.Errorf("no %s for %s in %v", code, entity, plan.Findings)
				}
			}
		})
	}
}

func TestInsomniaV4(t *testing.T) {
	plan := importFixture(t, "insomnia-v4.json")
	equal(t, plan.Format, ImportInsomnia)
	equal(t, plan.Content.Manifest.Name, "Fixture Insomnia")
	equal(t, plan.Content.Manifest.Description, "Workspace docs")
	// metaSortKey order, folders and requests mixed.
	equal(t, titles(plan.Content.Nodes), []string{"Users", "Create user", "Chained"})
	equal(t, titles(plan.Content.Nodes[0].Children), []string{"Get user", "Search"})

	get := request(t, plan, "Get user")
	equal(t, get.Description, "Reads one user.")
	equal(t, get.HTTP.URL, "{{base}}/users/{{userId}}")
	equal(t, get.HTTP.Query, rows(row("expand", "roles"), off("debug", "1")))
	// The folder's basic auth uses variables, which Tavo can't encode: reported, not guessed.
	if slices.ContainsFunc(get.HTTP.Headers, func(h model.KeyValue) bool { return h.Name == "Authorization" }) {
		t.Errorf("headers: %v", get.HTTP.Headers)
	}
	if !finding(plan.Findings, "auth-unsupported", "Get user") {
		t.Errorf("findings: %v", plan.Findings)
	}

	create := request(t, plan, "Create user")
	equal(t, create.HTTP.Body, text(`{"id": "{{$uuid}}", "at": "{{$isoTimestamp}}", "name": "{{name}}"}`, "application/json"))
	if !slices.Contains(create.HTTP.Headers, row("Authorization", "Bearer {{token}}")) {
		t.Errorf("headers: %v", create.HTTP.Headers)
	}

	search := request(t, plan, "Search")
	equal(t, search.HTTP.Body, text("q=ada", "application/x-www-form-urlencoded"))
	if !slices.Contains(search.HTTP.Headers, row("X-Key", "{{apiKey}}")) {
		t.Errorf("headers: %v", search.HTTP.Headers)
	}

	chained := request(t, plan, "Chained")
	if len(chained.HTTP.Headers) == 0 || !strings.HasPrefix(chained.HTTP.Headers[0].Value, "{%") || !finding(plan.Findings, "template-tag", "Chained") {
		t.Errorf("chained: %v %v", chained.HTTP.Headers, plan.Findings)
	}

	equal(t, names(plan.Content.Manifest.Variables), []string{"base", "name", "nested.host"})
	dev := plan.Content.Environments[0]
	equal(t, dev.Name, "Dev")
	equal(t, names(dev.Variables), []string{"userId", "token"})
	equal(t, dev.Variables[1].Secret, true)
	if !finding(plan.Findings, "folder-variables", "Users") || !finding(plan.Findings, "scripts", "Create user") {
		t.Errorf("findings: %v", plan.Findings)
	}
}

func TestInsomniaV5(t *testing.T) {
	plan := importFixture(t, "insomnia-v5.yaml")
	equal(t, plan.Format, ImportInsomnia)
	equal(t, plan.Content.Manifest.Name, "Fixture Insomnia v5")
	equal(t, titles(plan.Content.Nodes), []string{"Accounts", "Add note"})
	get := request(t, plan, "Get account")
	equal(t, get.Description, "Reads one account.")
	equal(t, get.HTTP.URL, "{{base}}/accounts/{{accountId}}")
	equal(t, get.HTTP.Query, rows(row("fields", "name,email"), off("trace", "1")))
	equal(t, get.HTTP.Headers, rows(row("X-Area", "accounts"), row("Accept", "application/json"), row("Authorization", "Bearer {{token}}")))
	equal(t, request(t, plan, "Add note").HTTP.Body, text("first line\nsecond {{literal}} braces \\{{kept}}", "text/plain"))
	equal(t, names(plan.Content.Manifest.Variables), []string{"base", "accountId"})
	production := plan.Content.Environments[0]
	equal(t, production.Name, "Production")
	equal(t, named(t, production.Variables, "token").Secret, true)
	if !finding(plan.Findings, "scripts", "Add note") {
		t.Errorf("findings: %v", plan.Findings)
	}
}

func TestOpenAPI30Yaml(t *testing.T) {
	plan := importFixture(t, "petstore-openapi-3.0.yaml")
	equal(t, plan.Format, ImportOpenAPI)
	equal(t, plan.FormatTitle, "OpenAPI 3.0.0")
	equal(t, plan.Content.Manifest.Name, "Swagger Petstore")
	equal(t, plan.Content.Manifest.Description, "A sample API that uses a petstore as an example to demonstrate features of the OpenAPI specification.")
	equal(t, titles(plan.Content.Nodes), []string{"pets", "health"})
	equal(t, titles(plan.Content.Nodes[0].Children), []string{"List all pets", "Create a pet", "Info for a specific pet"})

	list := request(t, plan, "List all pets")
	equal(t, list.HTTP.URL, "{{baseUrl}}/pets")
	equal(t, list.HTTP.Query, rows(off("limit", "")))
	equal(t, list.HTTP.Headers, rows(row("X-Request-ID", "abc-123"), row("X-API-KEY", "{{api_key}}")))

	create := request(t, plan, "Create a pet")
	equal(t, create.HTTP.Headers, rows(row("Authorization", "Bearer {{bearerauth}}")))
	equal(t, create.HTTP.Body, text("{\n  \"id\": 10,\n  \"name\": \"Rex\",\n  \"tag\": \"dog\"\n}", "application/json"))

	equal(t, request(t, plan, "Info for a specific pet").HTTP.URL, "{{baseUrl}}/pets/{{petId}}")
	equal(t, len(request(t, plan, "health").HTTP.Headers), 0)

	variables := plan.Content.Manifest.Variables
	equal(t, named(t, variables, "baseUrl").Value, "http://petstore.swagger.io/v1")
	equal(t, named(t, variables, "petId").Value, "42")
	equal(t, named(t, variables, "api_key").Secret, true)
	equal(t, named(t, variables, "bearerauth").Secret, true)
	equal(t, []string{plan.Content.Environments[0].Name, plan.Content.Environments[1].Name}, []string{"Production", "Sandbox"})
	equal(t, plan.Content.Environments[1].Variables[0].Value, "https://sandbox.petstore.test/v1")
}

func TestSwagger20(t *testing.T) {
	plan := importFixture(t, "petstore-swagger-2.0.json")
	equal(t, plan.FormatTitle, "Swagger 2.0")
	equal(t, plan.Content.Manifest.Variables[0].Value, "https://petstore.swagger.test/v2")
	add := request(t, plan, "Add a new pet")
	equal(t, add.HTTP.Body, text("{\n  \"name\": \"doggie\",\n  \"photoUrls\": []\n}", "application/json"))
	equal(t, add.HTTP.Headers, rows(row("Authorization", "Bearer {{petstore_auth}}")))
	login := request(t, plan, "Logs user into the system")
	equal(t, login.HTTP.Query, rows(row("username", ""), row("remember", "false")))
	equal(t, login.HTTP.Headers, rows(row("Authorization", "Basic {{basic}}")))
	equal(t, request(t, plan, "uploads an image").HTTP.URL, "{{baseUrl}}/pet/{{petId}}/uploadImage")
	if !hasCode(plan.Findings, "auth-token") || !finding(plan.Findings, "body-unsupported", "uploads an image") {
		t.Errorf("findings: %v", plan.Findings)
	}
}

func TestHarEntriesBecomeLiteralRequests(t *testing.T) {
	plan := importFixture(t, "browser.har")
	equal(t, plan.Format, ImportHAR)
	equal(t, titles(plan.Content.Nodes), []string{"GET shop.example.test/api/items", "POST shop.example.test/api/cart"})
	items := plan.Content.Requests()[0]
	equal(t, items.HTTP.URL, "https://shop.example.test/api/items")
	// The recorded encoding is kept, which Tavo sends unchanged.
	equal(t, items.HTTP.Query, rows(row("q", "lamp%20shade"), row("sort", "price"), row("sort", "name")))
	var headerNames []string
	for _, h := range items.HTTP.Headers {
		headerNames = append(headerNames, h.Name)
	}
	equal(t, headerNames, []string{"accept", "cookie", "x-template"})
	// A recorded value is literal: {{ is escaped so Tavo doesn't treat it as a reference.
	equal(t, items.HTTP.Headers[2].Value, `\{{not-a-variable}}`)
	if !strings.HasPrefix(items.HTTP.Headers[1].Value, "{{") {
		t.Errorf("cookie: %q", items.HTTP.Headers[1].Value)
	}
	cart := plan.Content.Requests()[1]
	equal(t, cart.HTTP.Headers, rows(row("Content-Type", "application/json")))
	equal(t, cart.HTTP.Body, text(`{"item":7,"note":"\{{x}}"}`, "application/json"))
}

func TestEnvFileBecomesAnEnvironment(t *testing.T) {
	plan := importFixture(t, "local.env")
	equal(t, plan.Format, ImportVariables)
	environment := plan.Content.Environments[0]
	equal(t, environment.Name, "local")
	equal(t, names(environment.Variables), []string{"BASE_URL", "API_TOKEN", "GREETING"})
	equal(t, environment.Variables[0].Value, "https://env.example.test")
	equal(t, environment.Variables[2].Value, "hello world")
	equal(t, environment.Variables[1].Secret, true)
	equal(t, plan.SecretValues[environment.Variables[1].ID], "fixture-env-token")
}

func TestJsonVariablesFromText(t *testing.T) {
	plan := planFrom(t, ImportSource{Text: `{"host": "a.example.test", "retries": 3, "debug": true}`, Name: "Clipboard"})
	equal(t, plan.Format, ImportVariables)
	var pairs []string
	for _, v := range plan.Content.Environments[0].Variables {
		pairs = append(pairs, v.Name+"="+v.Value)
	}
	equal(t, pairs, []string{"debug=true", "host=a.example.test", "retries=3"})
}
