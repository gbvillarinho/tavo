package interchange

import (
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/template"
)

// Postman Collection v2.0.0 and v2.1.0, and Postman environment and globals files. v2.0 writes
// authentication parameters as an object, v2.1 as a list of {key, value}; both are read.

func postmanCollectionDraft(root *node, schema string, r *report) (*draft, error) {
	var version string
	switch {
	case strings.Contains(schema, "v2.1"):
		version = "v2.1.0"
	case strings.Contains(schema, "v2.0"):
		version = "v2.0.0"
	default:
		return nil, unsupported("This Postman collection schema (" + schema + ") is not supported. In Postman, export the collection as v2.1.")
	}
	info := root.get("info")
	d := newDraft(info.get("name").textOr("Postman Collection"), "Postman Collection "+version)
	d.description = description(info.get("description"))
	entity := newEntity(KindCollection, model.NewID(), d.name)
	d.variables = postmanVariables(root.get("variable"), d.declaredSecrets, r, entity, "collection")
	d.auth = postmanAuth(root.get("auth"), noAuth)
	if postmanHasScripts(root.get("event")) {
		r.scripts(entity)
	}
	var err error
	d.items, err = postmanImportItems(root.get("item"), r, 0)
	return d, err
}

func postmanEnvironmentDraft(root *node, name string, r *report) *draft {
	globals := root.get("_postman_variable_scope").asString() == "globals"
	fallback, title := name, "Postman environment"
	if globals {
		fallback, title = "Postman Globals", "Postman globals"
	}
	environmentName := root.get("name").textOr(fallback)
	d := newDraft(environmentName, title)
	environment := newEnvironment(environmentName)
	entity := newEntity(KindEnvironment, environment.ID, environmentName)
	if globals {
		r.add("globals", Info, entity, "", "Postman globals are imported as an environment of the collection you choose.")
	}
	for _, value := range root.get("values").array() {
		key, ok := value.get("key").scalar()
		if !ok {
			continue
		}
		v := binding(key, r.doubleBrace(value.get("value").scalarText(), entity, "variable “"+key+"”"))
		if enabled, ok := value.get("enabled").truth(); ok {
			v.Enabled = enabled
		}
		if value.get("type").asString() == "secret" {
			d.declaredSecrets[v.ID] = true
		}
		environment.Variables = append(environment.Variables, v)
	}
	d.environments = []model.EnvironmentDocument{environment}
	return d
}

func postmanImportItems(value *node, r *report, depth int) ([]draftNode, error) {
	if depth >= 64 {
		return nil, unsupported("The collection's folders are nested too deeply.")
	}
	var nodes []draftNode
	for _, item := range value.array() {
		if !item.isObject() {
			continue
		}
		if !item.has("item") && item.has("request") {
			nodes = append(nodes, draftNode{request: postmanImportRequest(item, r)})
			continue
		}
		folder := newDraftFolder(item.get("name").scalarText())
		folder.description = description(item.get("description"))
		folder.auth = postmanAuth(item.get("auth"), inheritAuth)
		entity := newEntity(KindFolder, folder.id, folder.name)
		if postmanHasScripts(item.get("event")) {
			r.scripts(entity)
		}
		if len(item.get("variable").array()) > 0 {
			r.folderVariables(entity)
		}
		var err error
		if folder.items, err = postmanImportItems(item.get("item"), r, depth+1); err != nil {
			return nil, err
		}
		nodes = append(nodes, draftNode{folder: folder})
	}
	return nodes, nil
}

func postmanImportRequest(item *node, r *report) *draftRequest {
	request := newDraftRequest(item.get("name").scalarText())
	entity := newEntity(KindRequest, request.id, request.name)
	text := func(value, fieldName string) string { return r.doubleBrace(value, entity, fieldName) }

	source := item.get("request")
	if source == nil {
		return request
	}
	if url, ok := source.str(); ok {
		// The short form: a request that is only a URL, sent with GET.
		request.http.URL, request.http.Query = splitQuery(text(url, "URL"))
		return request
	}
	request.description = description(source.get("description"))
	request.http.Method = source.get("method").textOr("GET")
	request.auth = postmanAuth(source.get("auth"), inheritAuth)

	// Headers: a list of rows, or the legacy "Name: value" lines.
	if lines, ok := source.get("header").str(); ok {
		for line := range strings.FieldsFuncSeq(lines, func(c rune) bool { return c == '\n' || c == '\r' }) {
			name, value, found := strings.Cut(line, ":")
			if found {
				request.http.Headers = append(request.http.Headers, row(text(trimSpaces(name), "header"), text(trimSpaces(value), "header")))
			}
		}
	} else {
		for _, h := range source.get("header").array() {
			key, ok := h.get("key").scalar()
			if !ok {
				continue
			}
			request.http.Headers = append(request.http.Headers, model.KeyValue{
				Name: text(key, "header"), Value: text(h.get("value").scalarText(), "header “"+key+"”"), Enabled: !h.get("disabled").isTrue(),
			})
		}
	}

	postmanImportURL(source.get("url"), &request.http, entity, r)
	request.http.Body = postmanImportBody(source.get("body"), entity, r)

	if postmanHasScripts(item.get("event")) {
		r.scripts(entity)
	}
	if len(item.get("response").array()) > 0 {
		r.add("saved-responses", Info, entity, "examples", "Saved example responses are not imported.")
	}
	if behavior := item.get("protocolProfileBehavior").fields(); len(behavior) > 0 {
		var names []string
		for _, m := range behavior {
			names = append(names, m.key)
		}
		r.add("request-settings", Lossy, entity, "settings",
			"Postman request settings ("+strings.Join(names, ", ")+") are not imported; Tavo uses its own settings.")
	}
	return request
}

// postmanImportURL reads the URL. Postman keeps the query twice: in raw (enabled rows only) and in query
// (with disabled rows). The structured rows are used when present, so disabled and repeated parameters
// survive.
func postmanImportURL(value *node, http *model.HTTPRequest, entity Entity, r *report) {
	text := func(value, fieldName string) string { return r.doubleBrace(value, entity, fieldName) }
	if value == nil {
		return
	}
	if raw, ok := value.str(); ok {
		http.URL, http.Query = splitQuery(text(raw, "URL"))
		return
	}
	var base string
	raw, hasRaw := value.get("raw").scalar()
	if hasRaw {
		base, _ = splitQuery(raw)
	} else {
		host := value.get("host").scalarText()
		if value.get("host").isArray() {
			host = strings.Join(value.get("host").scalars(), ".")
		}
		path := value.get("path").scalarText()
		if value.get("path").isArray() {
			var segments []string
			for _, segment := range value.get("path").array() {
				if s, ok := segment.scalar(); ok {
					segments = append(segments, s)
				} else if s, ok := segment.get("value").scalar(); ok {
					segments = append(segments, s)
				}
			}
			path = strings.Join(segments, "/")
		}
		if protocol, ok := value.get("protocol").scalar(); ok {
			base = protocol + "://"
		}
		base += host
		if port, ok := value.get("port").scalar(); ok {
			base += ":" + port
		}
		if path != "" {
			base += "/" + path
		}
	}
	base = text(base, "URL")
	var pathValues []pathValue
	for _, variable := range value.get("variable").array() {
		key, ok := variable.get("key").scalar()
		if !ok {
			key, ok = variable.get("id").scalar()
		}
		if ok {
			pathValues = append(pathValues, pathValue{key, text(variable.get("value").scalarText(), "path variable “"+key+"”")})
		}
	}
	http.URL = r.substitutePathVariables(base, pathValues, entity)
	switch {
	case value.get("query").isArray():
		http.Query = []model.KeyValue{}
		for _, q := range value.get("query").array() {
			key, ok := q.get("key").scalar()
			if !ok && !q.has("value") {
				continue
			}
			http.Query = append(http.Query, model.KeyValue{
				Name: text(key, "query parameter"), Value: text(q.get("value").scalarText(), "query parameter “"+key+"”"), Enabled: !q.get("disabled").isTrue(),
			})
		}
	case hasRaw:
		_, http.Query = splitQuery(text(raw, "URL"))
	}
}

func postmanImportBody(value *node, entity Entity, r *report) model.Body {
	none := model.Body{Type: model.BodyNone}
	mode, ok := value.get("mode").str()
	if !ok || value.get("disabled").isTrue() {
		return none
	}
	text := func(value string) string { return r.doubleBrace(value, entity, "body") }
	switch mode {
	case "raw":
		language := "text"
		if l, ok := value.get("options").get("raw").get("language").str(); ok {
			language = l
		}
		return textBody(text(value.get("raw").scalarText()), languageContentType(strings.ToLower(language)))
	case "urlencoded":
		var fields []model.KeyValue
		for _, f := range value.get("urlencoded").array() {
			if key, ok := f.get("key").scalar(); ok {
				fields = append(fields, model.KeyValue{Name: text(key), Value: text(f.get("value").scalarText()), Enabled: !f.get("disabled").isTrue()})
			}
		}
		return r.formBody(fields, entity)
	case "graphql":
		graphql := value.get("graphql")
		r.add("graphql-as-json", Info, entity, "body", "The GraphQL query became the JSON body it is sent as.")
		return graphQLBody(text(graphql.get("query").scalarText()), text(graphql.get("variables").scalarText()))
	case "formdata":
		r.unsupportedBody("Multipart form", entity)
	case "file":
		r.unsupportedBody("File", entity)
	default:
		r.unsupportedBody("“"+mode+"”", entity)
	}
	return none
}

func postmanAuth(value *node, missing importedAuth) importedAuth {
	kind, ok := value.get("type").str()
	if !ok {
		return missing
	}
	// v2.1: [{key, value}]; v2.0: {key: value}.
	parameter := func(key string) string {
		section := value.get(kind)
		if section.isArray() {
			for _, p := range section.array() {
				if k, ok := p.get("key").scalar(); ok && k == key {
					return p.get("value").scalarText()
				}
			}
			return ""
		}
		return section.get(key).scalarText()
	}
	switch kind {
	case "noauth":
		return noAuth
	case "inherit":
		return inheritAuth
	case "bearer":
		return bearer(parameter("token"), "Bearer")
	case "basic":
		return basic(parameter("username"), parameter("password"))
	case "apikey":
		key := parameter("key")
		if key == "" {
			key = "X-API-Key"
		}
		return apiKey(key, parameter("value"), parameter("in") == "query")
	}
	return unsupportedAuth(kind)
}

func postmanHasScripts(events *node) bool {
	return slices.ContainsFunc(events.array(), func(event *node) bool {
		exec := event.get("script").get("exec")
		lines := exec.scalars()
		if line, ok := exec.scalar(); ok {
			lines = []string{line}
		}
		return slices.ContainsFunc(lines, func(l string) bool { return trimSpaces(l) != "" })
	})
}

func postmanVariables(value *node, declared map[model.ID]bool, r *report, entity Entity, scope string) []model.VariableBinding {
	var out []model.VariableBinding
	for _, item := range value.array() {
		key, ok := item.get("key").scalar()
		if !ok {
			if key, ok = item.get("id").scalar(); !ok {
				continue
			}
		}
		fieldName := scope + " variable “" + key + "”"
		v := binding(key, r.doubleBrace(item.get("value").scalarText(), entity, fieldName))
		v.Enabled = !item.get("disabled").isTrue()
		v.Description = description(item.get("description"))
		if item.get("type").asString() == "secret" {
			declared[v.ID] = true
		}
		if !template.IsValidName(key) {
			r.add("variable-name", Lossy, entity, fieldName,
				"“"+key+"” is not a valid Tavo variable name, so requests can't refer to it.", "Rename it with letters, digits, “_”, “.” and “-”.")
		}
		out = append(out, v)
	}
	return out
}
