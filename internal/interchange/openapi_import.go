package interchange

import (
	"slices"
	"strconv"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/template"
)

// OpenAPI 3.0 and 3.1, and Swagger 2.0. Each operation becomes a request, grouped in a folder per first
// tag, in document order. The server becomes {{baseUrl}} (one environment per server when there are
// several), path parameters become {{name}} collection variables, and security schemes become headers or
// query parameters that refer to secret variables without values. Only local $refs are resolved; nothing
// is fetched. Request bodies use the document's examples; schemas are not turned into samples.

var openAPIMethods = []string{"get", "put", "post", "delete", "options", "head", "patch", "trace"}

type openAPIReader struct {
	root     *node
	report   *report
	reported map[string]bool
}

// resolve follows local $ref JSON pointers with cycle and depth limits. External references are reported
// and left unresolved: Tavo never fetches during import.
func (o *openAPIReader) resolve(value *node, entity Entity) *node {
	seen := map[string]bool{}
	current := value
	for {
		reference, ok := current.get("$ref").str()
		if !ok {
			return current
		}
		if !strings.HasPrefix(reference, "#/") {
			if !o.reported[reference] {
				o.reported[reference] = true
				o.report.add("external-reference", Lossy, entity, reference,
					"References to other files or URLs are not followed; the referenced part is left out.")
			}
			return nil
		}
		if seen[reference] || len(seen) >= 32 {
			o.report.add("circular-reference", Lossy, entity, reference, "The reference is circular, so it was left out.")
			return nil
		}
		seen[reference] = true
		target := o.root
		for token := range strings.SplitSeq(reference[2:], "/") {
			key := unescapedOr(strings.ReplaceAll(strings.ReplaceAll(token, "~1", "/"), "~0", "~"))
			if index, err := strconv.Atoi(key); err == nil && target.isArray() {
				if index >= 0 && index < len(target.items) {
					target = target.items[index]
				} else {
					target = nil
				}
				continue
			}
			target = target.get(key)
		}
		if target == nil {
			o.report.add("missing-reference", Lossy, entity, reference, "The reference points to nothing in the document, so it was left out.")
			return nil
		}
		current = target
	}
}

type schemeRow struct {
	row     model.KeyValue
	inQuery bool
}

type openAPIServer struct{ url, label string }

func openAPIDraft(root *node, name string, r *report) (*draft, error) {
	swagger := root.has("swagger")
	product, version := "OpenAPI", root.get("openapi").scalarText()
	supported := strings.HasPrefix(version, "3.0") || strings.HasPrefix(version, "3.1")
	if swagger {
		product, version = "Swagger", root.get("swagger").scalarText()
		supported = version == "2.0"
	}
	if !supported {
		return nil, unsupported(product + " " + version + " is not supported. Tavo imports OpenAPI 3.0 and 3.1, and Swagger 2.0.")
	}
	info := root.get("info")
	d := newDraft(info.get("title").textOr(name), product+" "+version)
	d.description = info.get("description").scalarText()
	collection := newEntity(KindCollection, model.NewID(), d.name)
	o := &openAPIReader{root: root, report: r, reported: map[string]bool{}}

	// Servers → baseUrl.
	var servers []openAPIServer
	if swagger {
		scheme := "https"
		if schemes := root.get("schemes").array(); len(schemes) > 0 {
			scheme = schemes[0].textOr(scheme)
		}
		if host, ok := root.get("host").scalar(); ok {
			servers = []openAPIServer{{scheme + "://" + host + root.get("basePath").scalarText(), host}}
		}
	} else {
		for _, server := range root.get("servers").array() {
			url, ok := server.get("url").scalar()
			if !ok {
				continue
			}
			for _, m := range server.get("variables").fields() {
				url = strings.ReplaceAll(url, "{"+m.key+"}", m.value.get("default").scalarText())
			}
			servers = append(servers, openAPIServer{url, server.get("description").textOr(url)})
		}
	}
	if len(servers) > 0 {
		first := servers[0]
		if !strings.Contains(first.url, "://") {
			r.add("relative-server", Lossy, collection, "baseUrl",
				"The server URL “"+first.url+"” is relative to where the document is hosted, which Tavo doesn't know.", "Set baseUrl to the full server address.")
		}
		d.variables = append(d.variables, binding("baseUrl", escapeLiteral(first.url)))
		if len(servers) > 1 {
			for _, s := range servers {
				environment := newEnvironment(s.label)
				environment.Variables = []model.VariableBinding{binding("baseUrl", escapeLiteral(s.url))}
				d.environments = append(d.environments, environment)
			}
		}
	} else {
		d.variables = append(d.variables, binding("baseUrl", ""))
		r.add("no-server", Lossy, collection, "baseUrl", "The document names no server.", "Set the baseUrl variable.")
	}

	// Security schemes → rows referring to secret variables.
	schemes := root.get("components").get("securitySchemes")
	if swagger {
		schemes = root.get("securityDefinitions")
	}
	rows := map[string]schemeRow{}
	taken := map[string]bool{"baseUrl": true}
	for _, m := range schemes.fields() {
		key := m.key
		scheme := o.resolve(m.value, collection)
		if scheme == nil {
			scheme = m.value
		}
		variable := template.VariableName(key, taken)
		kind, in := scheme.get("type").asString(), scheme.get("in").asString()
		httpScheme := strings.ToLower(scheme.get("scheme").asString())
		switch {
		case kind == "http" && httpScheme == "bearer" || kind == "oauth2" || kind == "openIdConnect":
			rows[key] = schemeRow{row: row("Authorization", "Bearer {{"+variable+"}}")}
			if kind != "http" {
				r.add("auth-token", Lossy, collection, "security scheme “"+key+"”",
					"Tavo can't run the OAuth flow; requests send “Bearer {{"+variable+"}}”, so set that secret to an access token.")
			}
		case kind == "http" && httpScheme == "basic" || kind == "basic":
			rows[key] = schemeRow{row: row("Authorization", "Basic {{"+variable+"}}")}
		case kind == "apiKey" && (in == "header" || in == "query"):
			rows[key] = schemeRow{row(scheme.get("name").textOr(key), "{{"+variable+"}}"), in == "query"}
		default:
			r.add("auth-unsupported", Lossy, collection, "security scheme “"+key+"”", "This security scheme is not supported; requests that use it are imported without it.")
			continue
		}
		taken[variable] = true
		secret := binding(variable, "")
		secret.Secret = true
		secret.Description = "Imported security scheme “" + key + "”"
		if kind == "http" && httpScheme == "basic" {
			secret.Description = "Base64 of user:password"
		}
		d.variables = append(d.variables, secret)
	}
	defaultSecurity := root.get("security")

	// Paths → requests, grouped by first tag.
	var folders []*draftFolder
	folderNamed := func(tag string) *draftFolder {
		i := slices.IndexFunc(folders, func(f *draftFolder) bool { return f.name == tag })
		if i >= 0 {
			return folders[i]
		}
		folder := newDraftFolder(tag)
		folders = append(folders, folder)
		return folder
	}
	described := map[string]bool{}
	for _, tag := range root.get("tags").array() {
		if name, ok := tag.get("name").scalar(); ok && !described[name] {
			described[name] = true
			folderNamed(name).description = tag.get("description").scalarText()
		}
	}
	var rootRequests []draftNode
	pathVariables := map[string]string{}
	var pathVariableOrder []string
	for _, pathItem := range root.get("paths").fields() {
		path := pathItem.key
		item := o.resolve(pathItem.value, collection)
		if item == nil {
			continue
		}
		shared := item.get("parameters").array()
		for _, method := range openAPIMethods {
			operation := item.get(method)
			if operation == nil {
				continue
			}
			upper := strings.ToUpper(method)
			request := newDraftRequest(operation.get("summary").textOr(operation.get("operationId").textOr(upper + " " + path)))
			request.http.Method = upper
			entity := newEntity(KindRequest, request.id, request.name)
			request.description = operation.get("description").scalarText()
			if operation.get("deprecated").isTrue() {
				if request.description != "" {
					request.description += "\n\n"
				}
				request.description += "Deprecated."
			}

			// Operation parameters override path-item ones with the same name and location.
			var parameters []*node
			for _, raw := range slices.Concat(shared, operation.get("parameters").array()) {
				parameter := o.resolve(raw, entity)
				if parameter == nil {
					continue
				}
				parameters = slices.DeleteFunc(parameters, func(p *node) bool {
					return p.get("name").scalarText() == parameter.get("name").scalarText() && p.get("in").scalarText() == parameter.get("in").scalarText()
				})
				parameters = append(parameters, parameter)
			}
			url := "{{baseUrl}}" + escapeLiteral(path)
			var formFields []model.KeyValue
			for _, parameter := range parameters {
				name := parameter.get("name").scalarText()
				example, hasExample := o.exampleText(parameter, entity)
				field := model.KeyValue{Name: name, Value: escapeLiteral(example), Enabled: parameter.get("required").isTrue() || hasExample}
				switch parameter.get("in").asString() {
				case "path":
					if !template.IsValidName(name) {
						r.add("path-parameter", Lossy, entity, "path parameter “"+name+"”",
							"“"+name+"” can't be a Tavo variable name, so it stays as text in the URL.")
						continue
					}
					url = strings.ReplaceAll(url, "{"+name+"}", "{{"+name+"}}")
					if _, ok := pathVariables[name]; !ok {
						pathVariableOrder = append(pathVariableOrder, name)
					}
					if pathVariables[name] == "" {
						pathVariables[name] = example
					}
				case "query":
					request.http.Query = append(request.http.Query, field)
				case "header":
					request.http.Headers = append(request.http.Headers, field)
				case "formData":
					if parameter.get("type").asString() == "file" {
						r.unsupportedBody("File upload", entity)
					} else {
						formFields = append(formFields, row(escapeLiteral(name), escapeLiteral(example)))
					}
				case "body":
					consumesList := operation.get("consumes")
					if consumesList == nil {
						consumesList = root.get("consumes")
					}
					consumes := "application/json"
					if types := consumesList.scalars(); len(types) > 0 {
						consumes = types[0]
					}
					schema := parameter.get("schema")
					if schema != nil {
						schema = o.resolve(schema, entity)
					}
					sample := parameter.get("x-example")
					if sample == nil {
						sample = schema.get("example")
					}
					if sample != nil {
						request.http.Body = textBody(escapeLiteral(stringOrJSON(sample)), consumes)
					} else {
						request.http.Body = textBody("", consumes)
						r.add("no-example", Info, entity, "body", "The document has no example body, so the body is empty.")
					}
				case "cookie":
					r.add("cookie-parameter", Lossy, entity, "cookie “"+name+"”", "Cookie parameters are not imported.", "Add a Cookie header if the API needs it.")
				}
			}
			if len(formFields) > 0 {
				request.http.Body = r.formBody(formFields, entity)
			}
			request.http.URL = url
			if body := operation.get("requestBody"); body != nil {
				o.requestBody(body, &request.http, entity)
			}

			// Security: the first requirement the operation (or the document) lists.
			security := operation.get("security")
			if !security.isArray() {
				security = defaultSecurity
			}
			if requirements := security.array(); len(requirements) > 0 {
				for _, m := range requirements[0].fields() {
					scheme, ok := rows[m.key]
					switch {
					case !ok:
					case scheme.inQuery:
						request.http.Query = append(request.http.Query, scheme.row)
					default:
						request.http.Headers = append(request.http.Headers, scheme.row)
					}
				}
			}
			if operation.has("callbacks") {
				r.add("callbacks", Info, entity, "", "Callbacks are not imported.")
			}

			requestNode := draftNode{request: request}
			tags := operation.get("tags").array()
			if tag, ok := firstScalar(tags); ok {
				folder := folderNamed(tag)
				folder.items = append(folder.items, requestNode)
			} else {
				rootRequests = append(rootRequests, requestNode)
			}
		}
	}
	for _, folder := range folders {
		if len(folder.items) > 0 {
			d.items = append(d.items, draftNode{folder: folder})
		}
	}
	d.items = append(d.items, rootRequests...)
	var fromPaths []model.VariableBinding
	for _, name := range pathVariableOrder {
		fromPaths = append(fromPaths, binding(name, escapeLiteral(pathVariables[name])))
	}
	d.variables = slices.Insert(d.variables, 1, fromPaths...)
	if root.has("webhooks") {
		r.add("webhooks", Info, collection, "", "Webhooks are not imported.")
	}
	return d, nil
}

func firstScalar(items []*node) (string, bool) {
	if len(items) == 0 {
		return "", false
	}
	return items[0].scalar()
}

// stringOrJSON is an example as body text: a string as written, anything else as JSON.
func stringOrJSON(value *node) string {
	if s, ok := value.str(); ok {
		return s
	}
	return value.json()
}

func (o *openAPIReader) requestBody(raw *node, http *model.HTTPRequest, entity Entity) {
	content := o.resolve(raw, entity).get("content").fields()
	if len(content) == 0 {
		return
	}
	preferred := content[0]
	for _, matches := range []func(string) bool{
		func(t string) bool { return strings.Contains(strings.ToLower(t), "json") },
		func(t string) bool { return t == formContentType },
		func(t string) bool { return strings.HasPrefix(t, "text/") || strings.Contains(t, "xml") },
	} {
		if i := slices.IndexFunc(content, func(m member) bool { return matches(m.key) }); i >= 0 {
			preferred = content[i]
			break
		}
	}
	mediaType, media := preferred.key, preferred.value
	if len(content) > 1 {
		o.report.add("media-types", Info, entity, "body", "The body accepts "+strconv.Itoa(len(content))+" media types; “"+mediaType+"” was used.")
	}
	if strings.HasPrefix(mediaType, "multipart/") {
		o.report.unsupportedBody("Multipart form", entity)
		return
	}
	schema := media.get("schema")
	if schema != nil {
		schema = o.resolve(schema, entity)
	}
	example := media.get("example")
	if examples := media.get("examples").fields(); example == nil && len(examples) > 0 {
		example = o.resolve(examples[0].value, entity).get("value")
	}
	if example == nil {
		example = schema.get("example")
	}
	if example == nil {
		http.Body = textBody("", mediaType)
		o.report.add("no-example", Info, entity, "body", "The document has no example body, so the body is empty.")
		return
	}
	if mediaType == formContentType && example.isObject() {
		var fields []model.KeyValue
		for _, m := range example.members {
			value, ok := m.value.scalar()
			if !ok {
				value = m.value.json()
			}
			fields = append(fields, row(escapeLiteral(m.key), escapeLiteral(value)))
		}
		http.Body = o.report.formBody(fields, entity)
		return
	}
	http.Body = textBody(escapeLiteral(stringOrJSON(example)), mediaType)
}

// exampleText is the first example, default or enum value of a parameter, in that order.
func (o *openAPIReader) exampleText(parameter *node, entity Entity) (string, bool) {
	schema := parameter.get("schema")
	if schema != nil {
		schema = o.resolve(schema, entity)
	}
	value := parameter.get("example")
	if value == nil {
		value = parameter.get("x-example")
	}
	if examples := parameter.get("examples").fields(); value == nil && len(examples) > 0 {
		value = o.resolve(examples[0].value, entity).get("value")
	}
	for _, fallback := range []*node{schema.get("example"), schema.get("default"), parameter.get("default")} {
		if value == nil {
			value = fallback
		}
	}
	for _, enum := range [][]*node{schema.get("enum").array(), parameter.get("enum").array()} {
		if value == nil && len(enum) > 0 {
			value = enum[0]
		}
	}
	if value == nil || value.kind == nullNode {
		return "", false
	}
	if s, ok := value.scalar(); ok {
		return s, true
	}
	return value.json(), true
}
