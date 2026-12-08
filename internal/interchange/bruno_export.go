package interchange

import (
	"slices"
	"strconv"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
)

// Bruno OpenCollection 1.0.0, unbundled: opencollection.yml, a directory with folder.yml per folder, one
// .yml per request and environments/<name>.yml. Written to match the reader in Bruno 4.4.0, which:
//   - takes an item's name from info.name and orders siblings by info.seq;
//   - treats a missing auth as none and the string "inherit" as inherit;
//   - reads collection variables from request.variables;
//   - names an environment after its file, not its name key.

const brunoVersion = "1.0.0"

func writeBruno(source *Source, c content, r *report) Artifact {
	r.add("ids", Info, source.collectionEntity(), "", "Bruno files have no ids; importing creates new identities.")
	environments := brunoEnvironments(c.environments, r)
	if len(c.environments) > 1 {
		byName := slices.Clone(c.environments)
		slices.SortStableFunc(byName, func(a, b model.EnvironmentDocument) int {
			return strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name))
		})
		if !slices.EqualFunc(byName, c.environments, func(a, b model.EnvironmentDocument) bool { return a.ID == b.ID }) {
			r.add("environment-order", Lossy, source.collectionEntity(), "environments",
				"Bruno lists environments by name, so their Tavo order is not kept.")
		}
	}
	inDirectory := make([]File, len(environments))
	for i, e := range environments {
		inDirectory[i] = File{storage.EnvironmentsDirectory + "/" + e.Path, e.Data}
	}
	if !source.Scope.includesCollectionContent() {
		if len(environments) == 1 {
			return singleFile(environments[0].Path, environments[0].Data)
		}
		r.add("environment-files", Info, source.collectionEntity(), "",
			"Bruno has no environment-only file: copy the environments folder into a Bruno collection.")
		return Artifact{Layout: LayoutDirectory, SuggestedName: exportFileName(c.manifest.Name+" Bruno Environments", "Export"), Files: inDirectory}
	}

	files := []File{{"opencollection.yml", yamlFile(brunoCollection(source, c, r))}}
	var walk func(parent *model.ID, directory string)
	walk = func(parent *model.ID, directory string) {
		taken := map[string]bool{"folder.yml": true}
		if parent == nil {
			taken = map[string]bool{"opencollection.yml": true, storage.EnvironmentsDirectory: true}
		}
		children := source.children(parent)
		firstRequest := slices.IndexFunc(children, func(n storage.Node) bool { return n.Request != nil })
		if firstRequest >= 0 && slices.ContainsFunc(children[firstRequest:], func(n storage.Node) bool { return n.Folder != nil }) {
			entity := source.collectionEntity()
			if parent != nil {
				entity = newEntity(KindFolder, *parent, c.folders[*parent].Name)
			}
			r.add("mixed-order", Lossy, entity, "order", "Bruno orders folders and requests separately, so requests placed before folders here may move.")
		}
		folderSeq, requestSeq := 0, 0
		for _, n := range children {
			id := n.ID()
			if n.Request != nil {
				document := c.requests[id]
				requestSeq++
				name := storage.UniqueName(document.Name, id, ".yml", "request", taken)
				taken[name] = true
				files = append(files, File{directory + name, yamlFile(brunoRequest(document, requestSeq, r))})
				continue
			}
			folder := c.folders[id]
			folderSeq++
			name := storage.UniqueName(folder.Name, id, "", "folder", taken)
			taken[name] = true
			document := obj{{"info", obj{{"name", folder.Name}, {"type", "folder"}, {"seq", folderSeq}}}}
			if folder.Auth.Type == model.AuthInherit {
				document = append(document, field{"request", obj{{"auth", "inherit"}}})
			}
			if folder.Description != "" {
				document = append(document, field{"docs", brunoDocs(folder.Description)})
			}
			files = append(files, File{directory + name + "/folder.yml", yamlFile(document)})
			walk(&id, directory+name+"/")
		}
	}
	walk(nil, "")
	return Artifact{Layout: LayoutDirectory, SuggestedName: suggestedName(source, c), Files: append(files, inDirectory...)}
}

func brunoCollection(source *Source, c content, r *report) obj {
	entity := source.collectionEntity()
	document := obj{{"opencollection", brunoVersion}, {"info", obj{{"name", c.manifest.Name}}}}
	var vars []any
	for _, b := range r.foreignBindings(c.manifest.Variables, entity, "collection", true, true) {
		vars = append(vars, brunoVariable(b, r.translate(literalValue(b), doubleBraceDialect, entity, "collection variable “"+b.Name+"”", nil)))
	}
	if len(vars) > 0 {
		document = append(document, field{"request", obj{{"variables", vars}}})
	}
	if c.manifest.Description != "" {
		document = append(document, field{"docs", brunoDocs(c.manifest.Description)})
	}
	return document
}

// brunoDocs is collection and folder documentation, as Bruno 4.4.0 writes it.
func brunoDocs(text string) obj { return obj{{"content", text}, {"type", "text/markdown"}} }

func brunoFlags(o obj, b model.VariableBinding) obj {
	if !b.Enabled {
		o = append(o, field{"disabled", true})
	}
	return postmanDescribed(o, b.Description)
}

func brunoVariable(b model.VariableBinding, value string) obj {
	return brunoFlags(obj{{"name", b.Name}, {"value", value}}, b)
}

func brunoRequest(document model.RequestDocument, seq int, r *report) obj {
	http := document.HTTP
	entity := newEntity(KindRequest, document.ID, document.Name)
	text := func(value, fieldName string) string { return postmanText(r, entity, value, fieldName, nil) }

	// Bruno sends the URL and shows params beside it; the URL carries the enabled rows exactly as Tavo
	// would encode them, and the rows hold the same strings so the two agree.
	var params []any
	var sent []string
	for i, row := range http.Query {
		if row.Name == "" && row.Value == "" {
			continue
		}
		name := postmanText(r, entity, row.Name, "query parameter "+strconv.Itoa(i+1), &asQueryName)
		value := postmanText(r, entity, row.Value, "query parameter "+strconv.Itoa(i+1)+" “"+row.Name+"”", &asQueryValue)
		param := obj{{"name", name}, {"value", value}, {"type", "query"}}
		if row.Enabled {
			sent = append(sent, name+"="+value)
		} else {
			param = append(param, field{"disabled", true})
		}
		params = append(params, param)
	}
	var headers []any
	for i, row := range http.Headers {
		header := obj{
			{"name", text(row.Name, "header "+strconv.Itoa(i+1))},
			{"value", text(row.Value, "header "+strconv.Itoa(i+1)+" “"+row.Name+"”")},
		}
		if !row.Enabled {
			header = append(header, field{"disabled", true})
		}
		headers = append(headers, header)
	}

	details := obj{{"method", http.Method}, {"url", appendQuery(text(http.URL, "URL"), sent)}}
	var body obj
	if http.Body.Type == model.BodyText {
		// Bruno reads json, text and xml raw bodies and sets the matching content type.
		mode := bodyLanguage(http.Body.ContentType)
		if mode != "json" && mode != "xml" {
			mode = "text"
		}
		body = obj{{"type", mode}, {"data", text(http.Body.Text, "body")}}
		if _, has := contentTypeHeader(http); !has && impliedTypeDiffers(mode, http.Body.ContentType) {
			headers = append(headers, obj{{"name", "Content-Type"}, {"value", http.Body.ContentType}})
			r.add("content-type-header", Info, entity, "body",
				"Bruno sets the content type from the body mode, so “"+http.Body.ContentType+"” is written as a Content-Type header.")
		}
	}
	if len(headers) > 0 {
		details = append(details, field{"headers", headers})
	}
	if len(params) > 0 {
		details = append(details, field{"params", params})
	}
	if body != nil {
		details = append(details, field{"body", body})
	}
	if document.Auth.Type == model.AuthInherit {
		details = append(details, field{"auth", "inherit"})
	}
	request := obj{
		{"info", obj{{"name", document.Name}, {"type", "http"}, {"seq", seq}}},
		{"http", details},
	}
	if document.Description != "" {
		request = append(request, field{"docs", document.Description})
	}
	return request
}

func brunoEnvironments(environments []model.EnvironmentDocument, r *report) []File {
	taken := map[string]bool{}
	var files []File
	for _, environment := range environments {
		entity := newEntity(KindEnvironment, environment.ID, environment.Name)
		r.reviewForeignEnvironment(environment)
		// Bruno names the environment after the file, so the file must carry the exact name.
		name := environment.Name + ".yml"
		if exportFileName(environment.Name, "") == environment.Name && !taken[strings.ToLower(name)] {
			taken[strings.ToLower(name)] = true
		} else {
			name = uniqueFileName(environment.Name, ".yml", environment.ID, taken)
			r.add("environment-name", Lossy, entity, "name",
				"Bruno names environments after their file, and this name can't be a file name as is; it becomes “"+strings.TrimSuffix(name, ".yml")+"”.")
		}
		var vars []any
		for _, b := range r.foreignBindings(environment.Variables, entity, "environment", true, true) {
			if b.Secret {
				vars = append(vars, brunoFlags(obj{{"name", b.Name}, {"secret", true}}, b))
				continue
			}
			vars = append(vars, brunoVariable(b, r.translate(literalValue(b), doubleBraceDialect, entity, "environment variable “"+b.Name+"”", nil)))
		}
		document := obj{{"name", environment.Name}}
		if len(vars) > 0 {
			document = append(document, field{"variables", vars})
		}
		files = append(files, File{name, yamlFile(document)})
	}
	return files
}
