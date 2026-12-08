package interchange

import (
	"cmp"
	"math"
	"slices"
	"strconv"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/template"
)

// Insomnia export format 4 (JSON resources linked by parentId) and the v5 YAML files
// (collection.insomnia.rest/5.0 and environment.insomnia.rest/5.0; shape checked against Insomnia's
// import-v5-parser.ts). Templates are Nunjucks. The base environment becomes collection variables and
// sub-environments become environments. Nested environment objects become dotted names
// ({{ _.api.host }} → {{api.host}}).

const insomniaUnsupportedRequest = "This kind of request is not supported yet, so it was not imported."

// bySortKey orders resources by their sort key, keeping file order between equal keys.
func bySortKey(items []*node, key func(*node) *node) []*node {
	out := slices.Clone(items)
	slices.SortStableFunc(out, func(a, b *node) int { return cmp.Compare(key(a).float(), key(b).float()) })
	return out
}

func insomniaV4Draft(root *node, name string, r *report) (*draft, error) {
	if version, ok := root.get("__export_format").integer(); !ok || version != 4 {
		return nil, unsupported("Insomnia export format " + root.get("__export_format").textOr("?") +
			" is not supported. Export from Insomnia in its current format (v4 JSON or v5 YAML).")
	}
	resources := root.get("resources").array()
	var workspaces []*node
	children := map[string][]*node{}
	for _, resource := range resources {
		if resource.get("_type").asString() == "workspace" {
			workspaces = append(workspaces, resource)
		}
		parent := resource.get("parentId").scalarText()
		children[parent] = append(children[parent], resource)
	}
	title := name
	if len(workspaces) > 0 {
		title = workspaces[0].get("name").textOr(name)
	}
	d := newDraft(title, "Insomnia export format 4")
	if len(workspaces) == 1 {
		d.description = workspaces[0].get("description").scalarText()
	}
	collection := newEntity(KindCollection, model.NewID(), d.name)
	sorted := func(items []*node) []*node {
		return bySortKey(items, func(n *node) *node { return n.get("metaSortKey") })
	}

	var nodes func(parent string, depth int) ([]draftNode, error)
	nodes = func(parent string, depth int) ([]draftNode, error) {
		if depth >= 64 {
			return nil, unsupported("The export's folders are nested too deeply.")
		}
		var out []draftNode
		for _, resource := range sorted(children[parent]) {
			switch resource.get("_type").asString() {
			case "request_group":
				folder := newDraftFolder(resource.get("name").scalarText())
				folder.description = resource.get("description").scalarText()
				entity := newEntity(KindFolder, folder.id, folder.name)
				folder.auth = insomniaAuth(resource.get("authentication"), inheritAuth, r, entity)
				folder.headers = insomniaRows(resource.get("headers"), r, entity, "header")
				if len(resource.get("environment").fields()) > 0 {
					r.folderVariables(entity)
				}
				if insomniaHasScripts(resource) {
					r.scripts(entity)
				}
				var err error
				if folder.items, err = nodes(resource.get("_id").scalarText(), depth+1); err != nil {
					return nil, err
				}
				out = append(out, draftNode{folder: folder})
			case "request":
				out = append(out, draftNode{request: insomniaImportRequest(resource, r)})
			case "grpc_request", "websocket_request", "socketio_request", "mcp_request":
				entity := newEntity(KindRequest, model.NewID(), resource.get("name").scalarText())
				r.add("protocol-unsupported", Lossy, entity, "", insomniaUnsupportedRequest)
			}
		}
		return out, nil
	}

	reported := map[string]bool{}
	once := func(key string) bool {
		first := !reported[key]
		reported[key] = true
		return first
	}
	for _, workspace := range workspaces {
		workspaceID := workspace.get("_id").scalarText()
		items, err := nodes(workspaceID, 0)
		if err != nil {
			return nil, err
		}
		if len(workspaces) == 1 {
			d.items = items
		} else {
			folder := newDraftFolder(workspace.get("name").textOr("Workspace"))
			folder.items = items
			d.items = append(d.items, draftNode{folder: folder})
		}
		for _, resource := range children[workspaceID] {
			switch resource.get("_type").asString() {
			case "environment":
				// The base environment holds collection variables; its children are the environments.
				d.variables = append(d.variables, insomniaBindings(resource.get("data"), resource.get("dataPropertyOrder"), r, collection, "collection")...)
				for _, sub := range sorted(children[resource.get("_id").scalarText()]) {
					if sub.get("_type").asString() != "environment" {
						continue
					}
					environment := newEnvironment(sub.get("name").scalarText())
					entity := newEntity(KindEnvironment, environment.ID, environment.Name)
					environment.Variables = insomniaBindings(sub.get("data"), sub.get("dataPropertyOrder"), r, entity, "environment")
					d.environments = append(d.environments, environment)
				}
			case "api_spec":
				if once("api_spec") && resource.get("contents").scalarText() != "" {
					r.add("api-spec", Info, collection, "", "The design document is not imported; import it separately as OpenAPI if you need it.")
				}
			case "unit_test_suite":
				if once("tests") {
					r.scripts(collection, "Tests")
				}
			case "cookie_jar":
				if len(resource.get("cookies").array()) > 0 && once("cookies") {
					r.add("cookies", Info, collection, "", "Stored cookies are not imported.")
				}
			}
		}
	}
	if len(workspaces) > 1 {
		r.add("workspaces", Info, collection, "", "The export has "+strconv.Itoa(len(workspaces))+" workspaces; each became a folder.")
	}
	return d, nil
}

func insomniaHasScripts(resource *node) bool {
	scripts := []*node{
		resource.get("preRequestScript"), resource.get("afterResponseScript"),
		resource.get("scripts").get("preRequest"), resource.get("scripts").get("afterResponse"),
	}
	return slices.ContainsFunc(scripts, func(s *node) bool { return strings.TrimSpace(s.scalarText()) != "" })
}

func insomniaImportRequest(resource *node, r *report) *draftRequest {
	request := newDraftRequest(resource.get("name").scalarText())
	entity := newEntity(KindRequest, request.id, request.name)
	text := func(value, fieldName string) string { return r.nunjucks(value, entity, fieldName) }
	request.description = resource.get("description").textOr(resource.get("meta").get("description").scalarText())
	request.http.Method = resource.get("method").textOr("GET")
	// Insomnia sends the URL with its own query string, then the parameter rows.
	url := text(resource.get("url").scalarText(), "URL")
	var pathValues []pathValue
	for _, p := range resource.get("pathParameters").array() {
		if name, ok := p.get("name").scalar(); ok {
			pathValues = append(pathValues, pathValue{name, text(p.get("value").scalarText(), "path parameter “"+name+"”")})
		}
	}
	base, urlQuery := splitQuery(r.substitutePathVariables(url, pathValues, entity))
	request.http.URL = base
	request.http.Query = append(urlQuery, insomniaRows(resource.get("parameters"), r, entity, "query parameter")...)
	request.http.Headers = insomniaRows(resource.get("headers"), r, entity, "header")
	request.auth = insomniaAuth(resource.get("authentication"), inheritAuth, r, entity)

	body := resource.get("body")
	mimeType := body.get("mimeType").scalarText()
	raw, hasText := body.get("text").scalar()
	switch {
	case hasText && mimeType == "application/graphql":
		parsed, err := parseDocument(raw)
		if err != nil {
			parsed = nil
		}
		request.http.Body = graphQLBody(text(parsed.get("query").textOr(raw), "body"), text(parsed.get("variables").json(), "body"))
		r.add("graphql-as-json", Info, entity, "body", "The GraphQL query became the JSON body it is sent as.")
	case hasText:
		request.http.Body = textBody(text(raw, "body"), mimeType)
	case mimeType == formContentType:
		request.http.Body = r.formBody(insomniaRows(body.get("params"), r, entity, "form field"), entity)
	case mimeType == "multipart/form-data":
		r.unsupportedBody("Multipart form", entity)
	case body.has("fileName"):
		r.unsupportedBody("File", entity)
	}
	if insomniaHasScripts(resource) {
		r.scripts(entity)
	}
	return request
}

func insomniaRows(value *node, r *report, entity Entity, kind string) []model.KeyValue {
	out := []model.KeyValue{}
	for _, item := range value.array() {
		name, ok := item.get("name").scalar()
		if !ok || item.get("type").asString() == "file" {
			continue
		}
		out = append(out, model.KeyValue{
			Name:    r.nunjucks(name, entity, kind),
			Value:   r.nunjucks(item.get("value").scalarText(), entity, kind+" “"+name+"”"),
			Enabled: !item.get("disabled").isTrue(),
		})
	}
	return out
}

func insomniaAuth(value *node, missing importedAuth, r *report, entity Entity) importedAuth {
	kind, ok := value.get("type").str()
	if !ok {
		return missing
	}
	if value.get("disabled").isTrue() {
		return noAuth
	}
	text := func(key string) string { return r.nunjucks(value.get(key).scalarText(), entity, "authentication") }
	switch kind {
	case "none":
		return noAuth
	case "inherit":
		return inheritAuth
	case "bearer":
		prefix := value.get("prefix").scalarText()
		if prefix == "" {
			prefix = "Bearer"
		}
		return bearer(text("token"), prefix)
	case "basic":
		if value.get("useISO88591").isTrue() {
			r.add("auth-encoding", Lossy, entity, "authentication", "Insomnia encodes these credentials as ISO 8859-1; Tavo encodes them as UTF-8.")
		}
		return basic(text("username"), text("password"))
	case "apikey":
		return apiKey(text("key"), text("value"), value.get("addTo").asString() == "queryParams")
	}
	return unsupportedAuth(kind)
}

// insomniaBindings are environment data as bindings, in dataPropertyOrder when present.
func insomniaBindings(data, order *node, r *report, entity Entity, scope string) []model.VariableBinding {
	members := slices.Clone(data.fields())
	if keys := order.get("&"); keys.isArray() {
		position := map[string]int{}
		for i, key := range keys.scalars() {
			if _, ok := position[key]; !ok {
				position[key] = i
			}
		}
		rank := func(key string) int {
			if i, ok := position[key]; ok {
				return i
			}
			return math.MaxInt
		}
		slices.SortStableFunc(members, func(a, b member) int { return cmp.Compare(rank(a.key), rank(b.key)) })
	}
	out := []model.VariableBinding{}
	var add func(name string, value *node)
	add = func(name string, value *node) {
		fieldName := scope + " variable “" + name + "”"
		switch value.kind {
		case objectNode:
			for _, m := range value.members {
				add(name+"."+m.key, m.value)
			}
		case arrayNode:
			r.add("variable-array", Lossy, entity, fieldName, "Lists can't be variables in Tavo; the value became JSON text.")
			out = append(out, binding(name, value.json()))
		case nullNode:
			out = append(out, binding(name, ""))
		default:
			out = append(out, binding(name, r.nunjucks(value.scalarText(), entity, fieldName)))
		}
		if !template.IsValidName(name) {
			r.add("variable-name", Lossy, entity, fieldName, "“"+name+"” is not a valid Tavo variable name, so requests can't refer to it.")
		}
	}
	for _, m := range members {
		add(m.key, m.value)
	}
	return out
}

func insomniaV5Draft(root *node, name string, r *report) (*draft, error) {
	const environmentType = "environment.insomnia.rest/5.0"
	kind := root.get("type").asString()
	if kind != "collection.insomnia.rest/5.0" && kind != environmentType {
		return nil, unsupported("The Insomnia file type “" + kind + "” is not supported. Tavo imports collections (collection.insomnia.rest/5.0) and environments (environment.insomnia.rest/5.0).")
	}
	d := newDraft(root.get("name").textOr(name), "Insomnia v5 ("+kind+")")
	d.description = root.get("meta").get("description").scalarText()
	collection := newEntity(KindCollection, model.NewID(), d.name)
	d.headers = insomniaRows(root.get("headers"), r, collection, "header")
	d.auth = insomniaAuth(root.get("authentication"), noAuth, r, collection)
	if insomniaHasScripts(root) {
		r.scripts(collection)
	}
	if len(root.get("cookieJar").get("cookies").array()) > 0 {
		r.add("cookies", Info, collection, "", "Stored cookies are not imported.")
	}
	if root.has("testSuites") {
		r.scripts(collection, "Tests")
	}
	if len(root.get("spec").get("contents").fields()) > 0 {
		r.add("api-spec", Info, collection, "", "The design document is not imported; import it separately as OpenAPI if you need it.")
	}

	sorted := func(items []*node) []*node {
		return bySortKey(items, func(n *node) *node { return n.get("meta").get("sortKey") })
	}
	var nodes func(items []*node, depth int) ([]draftNode, error)
	nodes = func(items []*node, depth int) ([]draftNode, error) {
		if depth >= 64 {
			return nil, unsupported("The collection's folders are nested too deeply.")
		}
		var out []draftNode
		for _, item := range sorted(items) {
			if item.has("url") || item.has("method") {
				id := item.get("meta").get("id").scalarText()
				if item.has("reflectionApi") || strings.HasPrefix(id, "ws-req") || strings.HasPrefix(id, "socketio-req") {
					entity := newEntity(KindRequest, model.NewID(), item.get("name").scalarText())
					r.add("protocol-unsupported", Lossy, entity, "", insomniaUnsupportedRequest)
					continue
				}
				out = append(out, draftNode{request: insomniaImportRequest(item, r)})
				continue
			}
			folder := newDraftFolder(item.get("name").scalarText())
			folder.description = item.get("meta").get("description").scalarText()
			entity := newEntity(KindFolder, folder.id, folder.name)
			folder.auth = insomniaAuth(item.get("authentication"), inheritAuth, r, entity)
			folder.headers = insomniaRows(item.get("headers"), r, entity, "header")
			if len(item.get("environment").fields()) > 0 {
				r.folderVariables(entity)
			}
			if insomniaHasScripts(item) {
				r.scripts(entity)
			}
			var err error
			if folder.items, err = nodes(item.get("children").array(), depth+1); err != nil {
				return nil, err
			}
			out = append(out, draftNode{folder: folder})
		}
		return out, nil
	}
	var err error
	if d.items, err = nodes(root.get("collection").array(), 0); err != nil {
		return nil, err
	}

	base := root.get("environments")
	if base == nil {
		return d, nil
	}
	declareConfidential := func(source *node, bindings []model.VariableBinding) {
		confidential := source.get("confidentialKeys").scalars()
		for _, v := range bindings {
			if slices.Contains(confidential, v.Name) {
				d.declaredSecrets[v.ID] = true
			}
		}
	}
	d.variables = insomniaBindings(base.get("data"), base.get("dataPropertyOrder"), r, collection, "collection")
	for _, sub := range sorted(base.get("subEnvironments").array()) {
		environment := newEnvironment(sub.get("name").scalarText())
		entity := newEntity(KindEnvironment, environment.ID, environment.Name)
		environment.Variables = insomniaBindings(sub.get("data"), sub.get("dataPropertyOrder"), r, entity, "environment")
		declareConfidential(sub, environment.Variables)
		d.environments = append(d.environments, environment)
	}
	declareConfidential(base, d.variables)
	if kind == environmentType && len(d.environments) == 0 && len(d.variables) > 0 {
		// A global environment file: its base becomes one environment.
		environment := newEnvironment(base.get("name").textOr(d.name))
		environment.Variables = d.variables
		d.environments = []model.EnvironmentDocument{environment}
		d.variables = nil
	}
	return d, nil
}
