package interchange_test

import (
	"cmp"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	. "github.com/gbvillarinho/tavo/internal/interchange"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

// at walks decoded JSON by object keys and array indexes; nil when the path doesn't exist.
func at(value any, path ...any) any {
	for _, step := range path {
		switch step := step.(type) {
		case string:
			object, _ := value.(map[string]any)
			value = object[step]
		case int:
			array, _ := value.([]any)
			if step >= len(array) {
				return nil
			}
			value = array[step]
		}
	}
	return value
}

// pluck is the member key of every object in an array.
func pluck(value any, key string) []any {
	array, _ := value.([]any)
	out := []any{}
	for _, item := range array {
		out = append(out, at(item, key))
	}
	return out
}

func all(values ...any) []any { return values }

func equal(t *testing.T, got, want any) {
	t.Helper()
	if !reflect.DeepEqual(got, want) {
		t.Errorf("got %#v, want %#v", got, want)
	}
}

func decode(t *testing.T, data []byte) map[string]any {
	t.Helper()
	var out map[string]any
	if err := json.Unmarshal(data, &out); err != nil {
		t.Fatalf("%v in %s", err, data)
	}
	return out
}

func exportedFile(t *testing.T, plan *ExportPlan, suffix string) []byte {
	t.Helper()
	i := slices.IndexFunc(plan.Artifact.Files, func(f File) bool { return strings.HasSuffix(f.Path, suffix) })
	if i < 0 {
		t.Fatalf("no file %s", suffix)
	}
	return plan.Artifact.Files[i].Data
}

func filePaths(plan *ExportPlan) []string {
	var out []string
	for _, f := range plan.Artifact.Files {
		out = append(out, f.Path)
	}
	return out
}

func expectCodes(t *testing.T, plan *ExportPlan, codes ...string) {
	t.Helper()
	for _, code := range codes {
		if !hasCode(plan.Findings, code) {
			t.Errorf("no %q finding in %v", code, plan.Findings)
		}
	}
}

func noAuthObject() map[string]any { return map[string]any{"type": "noauth"} }

func TestPostmanKeepsHierarchyOrderIdsAndRows(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	plan := planExport(t, fixture.Root, collectionScope(), ExportPostman, ExportOptions{})
	equal(t, plan.Artifact.Layout, LayoutDirectory)
	equal(t, filePaths(plan), []string{"Shop.postman_collection.json", "Dev.postman_environment.json", "Prod.postman_environment.json"})
	collection := decode(t, exportedFile(t, plan, ".postman_collection.json"))
	lower := func(id model.ID) any { return strings.ToLower(id.String()) }
	equal(t, at(collection, "info", "_postman_id"), lower(fixture.CollectionID))
	equal(t, at(collection, "info", "schema"), "https://schema.getpostman.com/json/collection/v2.1.0/collection.json")

	// Mixed folder/request order with the tie resolved by name, as Tavo shows it.
	items := collection["item"]
	equal(t, pluck(items, "name"), all("Zeta", "Admin", "Health", "Users"))
	equal(t, pluck(items, "id"), all(lower(fixture.Zeta), lower(fixture.Admin), lower(fixture.Health), lower(fixture.Users)))

	// Explicit "none" becomes noauth; inherit is the absence of auth.
	equal(t, at(items, 2, "request", "auth"), noAuthObject())
	equal(t, at(items, 0, "request", "auth"), nil)
	equal(t, at(items, 3, "auth"), noAuthObject())
	equal(t, collection["auth"], noAuthObject())

	getUser := at(items, 3, "item", 0, "request")
	headers := at(getUser, "header")
	equal(t, pluck(headers, "key"), all("Authorization", "Accept", "X-Trace", "X-Off"))
	equal(t, at(headers, 2, "value"), "{{$guid}}")
	equal(t, at(headers, 3, "disabled"), true)
	url := at(getUser, "url")
	equal(t, at(url, "raw"), "{{base}}/users/{{user-id}}?fields=id,name&tag=a&tag=")
	equal(t, at(url, "host"), all("{{base}}"))
	equal(t, at(url, "path"), all("users", "{{user-id}}"))
	equal(t, pluck(at(url, "query"), "key"), all("fields", "tag", "tag", "debug"))
	equal(t, at(url, "query", 3, "disabled"), true)

	equal(t, at(items, 1, "item", 0, "request", "method"), "purge")

	// Variables: the shadowed duplicate is left out; the disabled one stays disabled; the secret has no value.
	variables := collection["variable"]
	equal(t, pluck(variables, "key"), all("base", "token", "empty", "legacy", "user-id"))
	equal(t, at(variables, 1, "value"), "")
	equal(t, at(variables, 3, "disabled"), true)
	equal(t, at(variables, 0, "description"), "API root")

	dev := decode(t, exportedFile(t, plan, "Dev.postman_environment.json"))
	equal(t, dev["_postman_variable_scope"], "environment")
	if dev["_postman_exported_at"] != nil || dev["_postman_exported_using"] != nil {
		t.Errorf("no fabricated producer claims: %v", dev)
	}
	equal(t, pluck(dev["values"], "type"), all("default", "secret", "default"))
	equal(t, at(dev, "values", 1, "value"), "")

	expectCodes(t, plan, "duplicate-variable", "secret-unset", "dynamic-value", "method-spelling", "path-interpolation",
		"description-dropped", "confirm-before-sending", "environment-order", "json-interpolation", "literal-template-syntax")
	if len(plan.Blockers(false)) == 0 || len(plan.Blockers(true)) != 0 {
		t.Errorf("blockers: %v", plan.Blockers(true))
	}
}

func TestPostmanRequestAloneIsOneFile(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	plan := planExport(t, fixture.Root, requestScope(fixture.Health), ExportPostman, ExportOptions{})
	equal(t, plan.Artifact.Layout, LayoutFile)
	equal(t, plan.Artifact.SuggestedName, "Shop - Health.postman_collection.json")
	url := at(decode(t, plan.Artifact.Files[0].Data), "item", 0, "request", "url")
	equal(t, at(url, "protocol"), "https")
	equal(t, at(url, "host"), all("api", "example", "test"))
}

func TestInsomniaBuildsOneResourceGraph(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	plan := planExport(t, fixture.Root, collectionScope(), ExportInsomnia, ExportOptions{})
	equal(t, plan.Artifact.Layout, LayoutFile)
	export := decode(t, plan.Artifact.Files[0].Data)
	equal(t, export["_type"], "export")
	equal(t, export["__export_format"], float64(4))
	equal(t, export["__export_date"], nil)
	resources, _ := export["resources"].([]any)
	byID := map[any]any{}
	for _, r := range resources {
		byID[at(r, "_id")] = r
	}
	equal(t, len(byID), len(resources))
	// Every parent exists, and the chain ends at the workspace.
	for _, r := range resources {
		if at(r, "_type") != "workspace" && byID[at(r, "parentId")] == nil {
			t.Errorf("%v has no parent", at(r, "name"))
		}
	}
	hex := func(prefix string, id model.ID) string {
		return prefix + strings.ReplaceAll(strings.ToLower(id.String()), "-", "")
	}
	create := byID[hex("req_", fixture.Create)]
	equal(t, at(create, "parentId"), hex("fld_", fixture.Deep))
	equal(t, at(byID[hex("fld_", fixture.Deep)], "parentId"), hex("fld_", fixture.Users))
	// References go through "_"; names Nunjucks would misread use brackets; literal braces stay literal.
	equal(t, at(byID[hex("req_", fixture.GetUser)], "url"), "{{ _.base }}/users/{{ _['user-id'] }}")
	equal(t, at(create, "body", "text"), `{"name": "{{ _.name }}{% raw %}", "literal": "{{kept}}"}{% endraw %}`)

	// Siblings sort by metaSortKey in Tavo order, folders and requests together.
	var top []any
	for _, r := range resources {
		if at(r, "parentId") == hex("wrk_", fixture.CollectionID) && (at(r, "_type") == "request" || at(r, "_type") == "request_group") {
			top = append(top, r)
		}
	}
	slices.SortFunc(top, func(a, b any) int {
		x, _ := at(a, "metaSortKey").(float64)
		y, _ := at(b, "metaSortKey").(float64)
		return cmp.Compare(x, y)
	})
	equal(t, pluck(top, "name"), all("Zeta", "Admin", "Health", "Users"))

	// The base environment holds the collection variables (no disabled or shadowed ones); sub-environments
	// hang below it.
	base := byID[hex("env_", fixture.CollectionID)]
	equal(t, at(base, "dataPropertyOrder", "&"), all("base", "token", "empty", "user-id"))
	equal(t, at(byID[hex("env_", fixture.Dev)], "parentId"), at(base, "_id"))
	expectCodes(t, plan, "disabled-variable", "duplicate-variable", "variable-name", "secret-unset")
}

func TestInsomniaRefusesTextItCantKeepLiteral(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	http := model.NewHTTPRequest()
	http.Method, http.URL = "POST", "{{base}}/z"
	http.Body = model.Body{Type: model.BodyText, Text: "{% raw %}{{x}}{% endraw %}", ContentType: "text/plain"}
	fixture.PutRequest(model.RequestDocument{ID: fixture.Zeta, Name: "Zeta", Order: 512, HTTP: http}, "zeta.request.json")
	plan := planExport(t, fixture.Root, requestScope(fixture.Zeta), ExportInsomnia, ExportOptions{})
	if !has(plan.Blockers(true), func(f Finding) bool { return f.Code == "literal-template-syntax" && f.Severity == Fatal }) {
		t.Errorf("findings: %v", plan.Findings)
	}
}

func TestEnvironmentsAloneImportAsAWorkspaceInInsomnia(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	plan := planExport(t, fixture.Root, environmentsScope(fixture.Prod), ExportInsomnia, ExportOptions{})
	resources := decode(t, plan.Artifact.Files[0].Data)["resources"]
	equal(t, pluck(resources, "_type"), all("workspace", "environment", "environment"))
	// Collection variables are not part of an environment export.
	equal(t, at(resources, 1, "data"), map[string]any{})
	expectCodes(t, plan, "imports-as-collection")
}

func TestBrunoWritesTheOpenCollectionLayout(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	plan := planExport(t, fixture.Root, collectionScope(), ExportBruno, ExportOptions{})
	equal(t, filePaths(plan), []string{
		"opencollection.yml", "zeta.yml", "admin/folder.yml", "admin/purge.yml", "health.yml",
		"users/folder.yml", "users/get-user.yml", "users/deep/folder.yml", "users/deep/create.yml",
		"environments/Dev.yml", "environments/Prod.yml",
	})
	text := func(path string) string { return string(exportedFile(t, plan, path)) }
	equal(t, text("users/folder.yml"), "info:\n  name: \"Users\"\n  type: \"folder\"\n  seq: 2\n")
	for path, want := range map[string]string{
		"admin/folder.yml":      "request:\n  auth: \"inherit\"\n",
		"users/deep/create.yml": `data: "{\"name\": \"{{name}}\", \"literal\": \"{{kept}}\"}"`,
		"environments/Dev.yml":  "- name: \"token\"\n    secret: true\n    description: \"Personal token\"",
	} {
		if !strings.Contains(text(path), want) {
			t.Errorf("%s:\n%s", path, text(path))
		}
	}
	// Folders and requests are ordered separately in Bruno: Zeta comes before folders in Tavo.
	expectCodes(t, plan, "mixed-order", "literal-template-syntax", "dynamic-value")
}

func TestBrunoEnvironmentNamesComeFromFileNames(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	fixture.PutEnvironment(model.EnvironmentDocument{ID: fixture.Prod, Name: "Prod/EU", Order: 2048}, "environments/prod.env.json")
	plan := planExport(t, fixture.Root, environmentsScope(fixture.Dev, fixture.Prod), ExportBruno, ExportOptions{})
	equal(t, filePaths(plan), []string{"environments/Dev.yml", "environments/Prod-EU.yml"})
	if !has(plan.Findings, func(f Finding) bool { return f.Code == "environment-name" && f.Entity.ID == fixture.Prod }) {
		t.Errorf("findings: %v", plan.Findings)
	}
}

// Bruno 4.4.0's own reader, run with Node when TAVO_BRUNO_READER points at the folder prepared by
// scripts/interop/bruno-reader.sh (an absolute path). Skipped otherwise: the reader comes from the owner's
// Bruno.app.
func TestBrunoReaderParsesTheExport(t *testing.T) {
	reader := os.Getenv("TAVO_BRUNO_READER")
	if reader == "" {
		t.Skip("TAVO_BRUNO_READER is not set")
	}
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	plan := planExport(t, fixture.Root, collectionScope(), ExportBruno, ExportOptions{})
	output := mustPublish(t, plan, filepath.Join(directory, "bruno"), true)
	data, err := exec.Command("node", filepath.Join(reader, "bruno-parse.js"), reader, output).Output()
	if err != nil {
		t.Fatal(err)
	}
	parsed := decode(t, data)

	getUser := at(parsed, "requests", "users/get-user.yml")
	equal(t, at(getUser, "name"), "Get user")
	equal(t, at(getUser, "request", "url"), "{{base}}/users/{{user-id}}?fields=id,name&tag=a&tag=")
	equal(t, at(getUser, "request", "auth", "mode"), "inherit")
	equal(t, pluck(at(getUser, "request", "headers"), "enabled"), all(true, true, true, false))
	equal(t, pluck(at(getUser, "request", "params"), "enabled"), all(true, true, true, false))
	equal(t, at(parsed, "requests", "health.yml", "request", "auth", "mode"), "none")
	equal(t, at(parsed, "requests", "users/deep/create.yml", "request", "body", "mode"), "json")
	equal(t, at(parsed, "folders", "users/folder.yml", "meta", "seq"), float64(2))
	equal(t, at(parsed, "folders", "users/folder.yml", "request", "auth", "mode"), "none")
	equal(t, at(parsed, "folders", "admin/folder.yml", "request", "auth", "mode"), "inherit")
	dev := at(parsed, "environments", "environments/Dev.yml", "variables")
	equal(t, pluck(dev, "name"), all("base", "token", "name"))
	equal(t, pluck(dev, "secret"), all(false, true, false))
	variables := at(parsed, "collection", "collectionRoot", "request", "vars", "req")
	equal(t, pluck(variables, "name"), all("base", "token", "empty", "legacy", "user-id"))
	equal(t, pluck(variables, "enabled"), all(true, true, true, false, true))
}
