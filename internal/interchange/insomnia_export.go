package interchange

import (
	"strconv"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
)

// Insomnia JSON export format 4: one workspace resource graph with explicit parent ids. Current Insomnia
// writes v5 YAML but still imports this format. Resource ids are derived from Tavo's shared ids, so the
// same collection always produces the same file. Collection variables become the base environment and
// each Tavo environment a sub-environment; nothing is promoted to Insomnia's globals.

func insomniaID(prefix string, id model.ID) string {
	return prefix + "_" + strings.ReplaceAll(lowerID(id), "-", "")
}

func writeInsomnia(source *Source, c content, r *report) Artifact {
	collection := source.collectionEntity()
	r.add("ids", Info, collection, "", "Insomnia resource ids are derived from Tavo's ids; variable ids have no place.")
	workspace, base := insomniaID("wrk", c.manifest.ID), insomniaID("env", c.manifest.ID)
	includes := source.Scope.includesCollectionContent()
	name, description := c.manifest.Name+" Environments", ""
	var collectionVariables []model.VariableBinding
	if includes {
		name, description, collectionVariables = c.manifest.Name, c.manifest.Description, c.manifest.Variables
	} else {
		r.add("imports-as-collection", Info, collection, "",
			"Insomnia imports environments as part of a workspace, so this file imports as a collection holding them.")
	}
	resources := []any{
		obj{{"_id", workspace}, {"_type", "workspace"}, {"parentId", nil}, {"name", name}, {"description", description}, {"scope", "collection"}},
		insomniaEnvironment(base, workspace, "Base Environment", 0, collectionVariables, collection, "collection", r),
	}
	for i, e := range c.environments {
		r.reviewForeignEnvironment(e)
		resources = append(resources, insomniaEnvironment(insomniaID("env", e.ID), base, e.Name, (i+1)*1000,
			e.Variables, newEntity(KindEnvironment, e.ID, e.Name), "environment", r))
	}

	if includes {
		var walk func(parent *model.ID, parentID string)
		walk = func(parent *model.ID, parentID string) {
			for i, n := range source.children(parent) {
				sortKey, id := (i+1)*1000, n.ID()
				if n.Request != nil {
					resources = append(resources, insomniaRequest(c.requests[id], parentID, sortKey, r))
					continue
				}
				folder := c.folders[id]
				resourceID := insomniaID("fld", id)
				resource := obj{
					{"_id", resourceID}, {"_type", "request_group"}, {"parentId", parentID},
					{"name", folder.Name}, {"description", folder.Description},
					{"environment", obj{}}, {"environmentPropertyOrder", nil}, {"metaSortKey", sortKey},
				}
				if folder.Auth.Type == model.AuthNone {
					resource = append(resource, field{"authentication", obj{{"type", "none"}}})
				}
				resources = append(resources, resource)
				walk(&id, resourceID)
			}
		}
		walk(nil, workspace)
	}

	export := obj{{"_type", "export"}, {"__export_format", 4}, {"__export_source", "tavo:" + model.Version}, {"resources", resources}}
	return singleFile(exportFileName(suggestedName(source, c), "Export")+".insomnia.json", jsonFile(export))
}

func insomniaEnvironment(id, parent, name string, sortKey int, bindings []model.VariableBinding, entity Entity, scope string, r *report) obj {
	// An object map can hold neither disabled bindings nor two values for one name.
	data, keys := obj{}, []any{}
	for _, b := range r.foreignBindings(bindings, entity, scope, false, false) {
		data = append(data, field{b.Name, r.translate(literalValue(b), insomniaDialect, entity, scope+" variable “"+b.Name+"”", nil)})
		keys = append(keys, b.Name)
	}
	return obj{
		{"_id", id}, {"_type", "environment"}, {"parentId", parent}, {"name", name},
		{"data", data}, {"dataPropertyOrder", obj{{"&", keys}}},
		{"color", nil}, {"isPrivate", false}, {"metaSortKey", sortKey},
	}
}

func insomniaRequest(document model.RequestDocument, parentID string, sortKey int, r *report) obj {
	http := document.HTTP
	entity := newEntity(KindRequest, document.ID, document.Name)
	text := func(value, fieldName string) string {
		return r.translate(value, insomniaDialect, entity, fieldName, nil)
	}
	rows := func(rows []model.KeyValue, kind string) []any {
		out := []any{}
		for i, row := range rows {
			if kind == "query parameter" && row.Name == "" && row.Value == "" {
				continue
			}
			out = append(out, obj{
				{"name", text(row.Name, kind+" "+strconv.Itoa(i+1))},
				{"value", text(row.Value, kind+" "+strconv.Itoa(i+1)+" “"+row.Name+"”")},
				{"disabled", !row.Enabled},
			})
		}
		return out
	}
	body, auth := obj{}, obj{}
	if http.Body.Type == model.BodyText {
		body = obj{{"mimeType", http.Body.ContentType}, {"text", text(http.Body.Text, "body")}}
	}
	if document.Auth.Type == model.AuthNone {
		auth = obj{{"type", "none"}}
	}
	return obj{
		{"_id", insomniaID("req", document.ID)}, {"_type", "request"}, {"parentId", parentID},
		{"name", document.Name}, {"description", document.Description},
		{"url", text(http.URL, "URL")}, {"method", http.Method},
		{"body", body}, {"parameters", rows(http.Query, "query parameter")}, {"headers", rows(http.Headers, "header")},
		{"authentication", auth},
		{"metaSortKey", sortKey}, {"settingEncodeUrl", true},
	}
}
