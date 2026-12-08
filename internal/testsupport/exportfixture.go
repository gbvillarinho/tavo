package testsupport

import (
	"io/fs"
	"os"
	"path/filepath"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
)

// ExportFixture is a synthetic collection that exercises export: mixed sibling order with a tie, nested
// folders, both auth choices, duplicate, disabled and empty bindings, secrets shadowing literals, a custom
// method, repeated headers, disabled rows, templates and dynamic values. Every value is invented; hosts
// use the reserved .test domain. Files are written directly so orders can tie.
//
// Root order: Zeta (512), Admin folder (1024) and Health (1024, tie: name decides), Users folder (2048).
// Users: Get user (1024), Deep folder (2048) holding Create; Admin holds Purge.
type ExportFixture struct {
	Root                                                                              string
	CollectionID, Users, Deep, Admin, Health, Zeta, GetUser, Create, Purge, Dev, Prod model.ID
	t                                                                                 testing.TB
}

// NewExportFixture writes the collection into directory/Shop.
func NewExportFixture(t testing.TB, directory string) *ExportFixture {
	t.Helper()
	f := &ExportFixture{Root: filepath.Join(directory, "Shop"), t: t}
	for _, id := range []*model.ID{&f.CollectionID, &f.Users, &f.Deep, &f.Admin, &f.Health, &f.Zeta, &f.GetUser, &f.Create, &f.Purge, &f.Dev, &f.Prod} {
		*id = model.NewID()
	}
	inherit, none := model.Auth{Type: model.AuthInherit}, model.Auth{Type: model.AuthNone}

	f.PutCollection(model.CollectionManifest{ID: f.CollectionID, Name: "Shop", Auth: none, Variables: []model.VariableBinding{
		with(Literal("base", "https://api.example.test"), func(v *model.VariableBinding) { v.Description = "API root" }),
		Secret("token"),
		Literal("empty", ""),
		with(Literal("legacy", "old"), func(v *model.VariableBinding) { v.Enabled = false }),
		Literal("base", "https://shadowed.example.test"),
		Literal("user-id", "42"),
	}})
	request := func(id model.ID, name string, order int, auth model.Auth, method, url string) model.RequestDocument {
		http := model.NewHTTPRequest()
		http.Method, http.URL = method, url
		return model.RequestDocument{ID: id, Name: name, Order: order, Auth: auth, HTTP: http}
	}
	f.PutRequest(request(f.Zeta, "Zeta", 512, inherit, "GET", "{{base}}/zeta"), "zeta.request.json")
	f.PutFolder(model.FolderManifest{ID: f.Admin, Name: "Admin", Order: 1024, Auth: inherit}, "admin/folder.json")
	f.PutRequest(request(f.Purge, "Purge", 1024, inherit, "purge", "{{base}}/cache"), "admin/purge.request.json")
	f.PutRequest(request(f.Health, "Health", 1024, none, "GET", "https://api.example.test/health"), "health.request.json")
	f.PutFolder(model.FolderManifest{ID: f.Users, Name: "Users", Order: 2048, Auth: none}, "users/folder.json")

	get := request(f.GetUser, "Get user", 1024, inherit, "GET", "{{base}}/users/{{user-id}}")
	get.HTTP.Query = []model.KeyValue{Row("fields", "id,name"), Row("tag", "a"), Row("tag", ""), Disabled("debug", "1")}
	get.HTTP.Headers = []model.KeyValue{Row("Authorization", "Bearer {{token}}"), Row("Accept", "application/json"), Row("X-Trace", "{{$uuid}}"), Disabled("X-Off", "1")}
	f.PutRequest(get, "users/get-user.request.json")

	f.PutFolder(model.FolderManifest{ID: f.Deep, Name: "Deep", Order: 2048, Auth: inherit}, "users/deep/folder.json")
	create := request(f.Create, "Create", 1024, inherit, "POST", "{{base}}/users")
	create.HTTP.Headers = []model.KeyValue{Row("Content-Type", "application/json")}
	create.HTTP.Body = model.Body{Type: model.BodyText, Text: `{"name": "{{name}}", "literal": "\{{kept}}"}`, ContentType: "application/json"}
	f.PutRequest(create, "users/deep/create.request.json")

	f.PutEnvironment(model.EnvironmentDocument{ID: f.Dev, Name: "Dev", Order: 1024, Variables: []model.VariableBinding{
		Literal("base", "http://localhost:8080"),
		with(Secret("token"), func(v *model.VariableBinding) { v.Description = "Personal token" }),
		Literal("name", "Ada"),
	}}, "environments/dev.env.json")
	f.PutEnvironment(model.EnvironmentDocument{ID: f.Prod, Name: "Prod", Order: 2048, ConfirmBeforeSending: true,
		Variables: []model.VariableBinding{Literal("base", "")}}, "environments/prod.env.json")
	return f
}

// Literal, Secret, Row and Disabled build bindings and rows for fixtures.
func Literal(name, value string) model.VariableBinding {
	return model.VariableBinding{ID: model.NewID(), Name: name, Value: value, Enabled: true}
}

func Secret(name string) model.VariableBinding {
	return model.VariableBinding{ID: model.NewID(), Name: name, Secret: true, Enabled: true}
}

func Row(name, value string) model.KeyValue {
	return model.KeyValue{Name: name, Value: value, Enabled: true}
}

func Disabled(name, value string) model.KeyValue { return model.KeyValue{Name: name, Value: value} }

func with(v model.VariableBinding, change func(*model.VariableBinding)) model.VariableBinding {
	change(&v)
	return v
}

func (f *ExportFixture) PutCollection(m model.CollectionManifest) {
	f.t.Helper()
	data, err := model.MarshalCollection(m.Normalized())
	f.put("collection.json", data, err)
}

func (f *ExportFixture) PutFolder(m model.FolderManifest, path string) {
	f.t.Helper()
	data, err := model.MarshalFolder(m)
	f.put(path, data, err)
}

func (f *ExportFixture) PutRequest(d model.RequestDocument, path string) {
	f.t.Helper()
	if d.Auth.Type == "" {
		d.Auth.Type = model.AuthInherit
	}
	data, err := model.MarshalRequest(d.Normalized())
	f.put(path, data, err)
}

func (f *ExportFixture) PutEnvironment(d model.EnvironmentDocument, path string) {
	f.t.Helper()
	data, err := model.MarshalEnvironment(d.Normalized())
	f.put(path, data, err)
}

func (f *ExportFixture) put(path string, data []byte, err error) {
	f.t.Helper()
	if err != nil {
		f.t.Fatal(err)
	}
	f.Write(path, string(data))
}

// Path is the file at the slash-separated path below the root.
func (f *ExportFixture) Path(path string) string {
	return filepath.Join(f.Root, filepath.FromSlash(path))
}

// Write writes text at path below the root.
func (f *ExportFixture) Write(path, text string) {
	f.t.Helper()
	WriteFile(f.t, f.Path(path), text)
}

// WriteFile writes text to file, creating its directories.
func WriteFile(t testing.TB, file, text string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}

// ReadFile returns a file's content.
func ReadFile(t testing.TB, file string) string {
	t.Helper()
	data, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

// Tree is every regular file below root with its content, keyed by slash-separated relative path, hidden
// files included.
func Tree(t testing.TB, root string) map[string]string {
	t.Helper()
	out := map[string]string{}
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || !entry.Type().IsRegular() {
			return err
		}
		relative, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		data, err := os.ReadFile(path)
		out[filepath.ToSlash(relative)] = string(data)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// Entries are the names directly inside directory, sorted.
func Entries(t testing.TB, directory string) []string {
	t.Helper()
	entries, err := os.ReadDir(directory)
	if err != nil {
		t.Fatal(err)
	}
	names := []string{}
	for _, e := range entries {
		names = append(names, e.Name())
	}
	return names
}
