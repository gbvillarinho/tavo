package interchange

import (
	"context"
	"errors"
	"slices"
	"strconv"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
)

// What to do when an imported collection variable has the name of one the destination already has.
const (
	KeepExisting = "keepExisting"
	UseImported  = "useImported"
)

// Conflict is something in the destination the import collides with, and what will happen.
type Conflict struct {
	// Kind is variable, environment, folder or collection.
	Kind    string `json:"kind"`
	Name    string `json:"name"`
	Message string `json:"message"`
}

// PreparedImport is an import made ready for one destination: final ids and names, merged variables and
// conflicts. Building one writes nothing; CreateImported or CommitImport writes it.
type PreparedImport struct {
	Content ImportedCollection `json:"content"`
	// SecretValues are values for secret bindings by their final id, for the credential store. Never
	// written to files.
	SecretValues map[model.ID]string `json:"-"`
	Conflicts    []Conflict          `json:"conflicts"`
	// variables are the collection's variables after the import into an existing one; nil if unchanged.
	variables []model.VariableBinding
	parent    *model.ID
}

// PrepareNewCollection is the import as a new collection named name. A Tavo collection keeps its ids.
func (p *ImportPlan) PrepareNewCollection(name string) *PreparedImport {
	content := p.Content
	content.Manifest.Name = name
	return &PreparedImport{Content: content, SecretValues: p.SecretValues, Conflicts: []Conflict{}}
}

// Prepare is the import added to an existing collection, inside parent (nil for the top level). Folders and
// requests go into one new folder named after the import (a single request is added as is), environments
// are added with distinct names, and collection variables are merged by name as policy says. Everything
// gets new ids, so nothing can collide with what the collection already has.
func (p *ImportPlan) Prepare(snapshot storage.Snapshot, parent *model.ID, policy string) *PreparedImport {
	// renewed maps a binding's id in the plan to its id after the import, for the secret values.
	renewed := map[model.ID]model.ID{}
	renew := func(bindings []model.VariableBinding) []model.VariableBinding {
		out := slices.Clone(bindings)
		for i := range out {
			id := model.NewID()
			renewed[out[i].ID] = id
			out[i].ID = id
		}
		return out
	}
	conflicts := []Conflict{}

	// Collection variables, merged by name.
	merged := slices.Clone(snapshot.Manifest.Variables)
	imported := renew(p.Content.Manifest.Variables)
	for i, v := range imported {
		original := p.Content.Manifest.Variables[i].ID
		index := slices.IndexFunc(merged, func(m model.VariableBinding) bool { return m.Name == v.Name })
		if index < 0 {
			merged = append(merged, v)
			continue
		}
		existing := merged[index]
		_, hasValue := p.SecretValues[original]
		if existing.Secret == v.Secret && literalValue(existing) == literalValue(v) && !(hasValue && v.Secret) {
			continue
		}
		if policy != UseImported {
			conflicts = append(conflicts, Conflict{"variable", v.Name, "The collection already has “" + v.Name + "”; its value is kept."})
			delete(renewed, original)
			continue
		}
		conflicts = append(conflicts, Conflict{"variable", v.Name, "The collection already has “" + v.Name + "”; the imported value replaces it."})
		merged[index].Secret, merged[index].Value, merged[index].Enabled = v.Secret, v.Value, v.Enabled
		if v.Description != "" {
			merged[index].Description = v.Description
		}
		renewed[original] = existing.ID
	}

	taken := map[string]bool{}
	for _, e := range snapshot.Environments {
		taken[strings.ToLower(e.Document.Name)] = true
	}
	var environments []model.EnvironmentDocument
	for _, environment := range p.Content.Environments {
		environment.ID = model.NewID()
		environment.Variables = renew(environment.Variables)
		original := environment.Name
		if environment.Name = distinctName(original, taken); environment.Name != original {
			conflicts = append(conflicts, Conflict{"environment", original,
				"An environment named “" + original + "” exists; the imported one is added as “" + environment.Name + "”."})
		}
		taken[strings.ToLower(environment.Name)] = true
		environments = append(environments, environment)
	}

	nodes := renewItems(p.Content.Nodes)
	if len(nodes) > 1 || len(nodes) == 1 && nodes[0].Request == nil {
		siblings := map[string]bool{}
		for _, n := range snapshot.Children(parent) {
			if n.Folder != nil {
				siblings[strings.ToLower(n.Folder.Manifest.Name)] = true
			} else {
				siblings[strings.ToLower(n.Request.Document.Name)] = true
			}
		}
		wanted := p.Content.Manifest.Name
		name := distinctName(wanted, siblings)
		if name != wanted {
			conflicts = append(conflicts, Conflict{"folder", wanted, "“" + wanted + "” already exists here; the import is added as “" + name + "”."})
		}
		nodes = []storage.Item{{
			Folder:   &model.FolderManifest{ID: model.NewID(), Name: name, Auth: model.Auth{Type: model.AuthInherit}, Description: p.Content.Manifest.Description},
			Children: nodes,
		}}
	}

	values := map[model.ID]string{}
	for original, value := range p.SecretValues {
		if id, ok := renewed[original]; ok {
			values[id] = value
		}
	}
	manifest := snapshot.Manifest
	manifest.Variables = merged
	prepared := &PreparedImport{
		Content:      ImportedCollection{Manifest: manifest, Nodes: nodes, Environments: environments},
		SecretValues: values, Conflicts: conflicts, parent: parent,
	}
	if !slices.Equal(merged, snapshot.Manifest.Variables) {
		prepared.variables = merged
	}
	return prepared
}

// distinctName is name, or name with the first number that makes it differ (ignoring case) from taken.
func distinctName(name string, taken map[string]bool) string {
	result := name
	for suffix := 2; taken[strings.ToLower(result)]; suffix++ {
		result = name + " " + strconv.Itoa(suffix)
	}
	return result
}

// renewItems copies items giving every folder and request a new id.
func renewItems(items []storage.Item) []storage.Item {
	out := []storage.Item{}
	for _, item := range items {
		if item.Folder != nil {
			folder := *item.Folder
			folder.ID = model.NewID()
			out = append(out, storage.Item{Folder: &folder, Children: renewItems(item.Children)})
			continue
		}
		document := *item.Request
		document.ID = model.NewID()
		out = append(out, storage.Item{Request: &document})
	}
	return out
}

func importCancelled(err error) error {
	if errors.Is(err, storage.ErrCancelled) {
		return &ImportError{Kind: ImportCancelled}
	}
	return err
}

// CreateImported writes a prepared import as a new collection at path, which must not exist. The directory
// appears complete or not at all.
func CreateImported(ctx context.Context, prepared *PreparedImport, path string) error {
	content := prepared.Content
	files, err := storage.CollectionFiles(content.Manifest, content.Nodes, content.Environments)
	if err != nil {
		return err
	}
	return importCancelled(storage.PublishNewDirectory(path, files, func() bool { return ctx.Err() != nil }))
}

// CommitImport adds a prepared import to an open collection and returns the id of the folder or request
// added, if any.
func CommitImport(ctx context.Context, store *storage.Store, prepared *PreparedImport) (*model.ID, error) {
	addition := storage.Addition{Parent: prepared.parent, Environments: prepared.Content.Environments, Variables: prepared.variables}
	if len(prepared.Content.Nodes) > 0 {
		addition.Item = &prepared.Content.Nodes[0]
	}
	added, err := store.Import(addition, func() bool { return ctx.Err() != nil })
	return added, importCancelled(err)
}
