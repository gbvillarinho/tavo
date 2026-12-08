package interchange

import (
	"strconv"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
)

// Postman Collection v2.1.0 (*.postman_collection.json) and Postman desktop environment files
// (*.postman_environment.json). No export timestamp or producer claim is written. Folder and request ids
// are kept as item ids, the collection id as _postman_id; variable binding ids have no place.

const postmanSchema = "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"

var postmanNoAuth = obj{{"type", "noauth"}}

func lowerID(id model.ID) string { return strings.ToLower(id.String()) }

func writePostman(source *Source, c content, r *report) Artifact {
	r.add("ids", Info, source.collectionEntity(), "", "Postman keeps the collection, folder, request and environment ids but not variable ids.")
	var environments []File
	taken := map[string]bool{}
	for _, e := range c.environments {
		name := uniqueFileName(e.Name, ".postman_environment.json", e.ID, taken)
		environments = append(environments, File{name, jsonFile(postmanEnvironment(e, r))})
	}
	if len(c.environments) > 1 {
		r.add("environment-order", Lossy, source.collectionEntity(), "environments",
			"Postman imports each environment separately, so their order is not kept.")
	}
	if !source.Scope.includesCollectionContent() {
		if len(environments) == 1 {
			return singleFile(environments[0].Path, environments[0].Data)
		}
		return Artifact{Layout: LayoutDirectory, SuggestedName: exportFileName(c.manifest.Name+" Environments", "Export"), Files: environments}
	}

	base := suggestedName(source, c)
	name := uniqueFileName(base, ".postman_collection.json", c.manifest.ID, taken)
	collection := jsonFile(postmanCollection(source, c, r))
	if len(environments) == 0 {
		return singleFile(name, collection)
	}
	return Artifact{Layout: LayoutDirectory, SuggestedName: base, Files: append([]File{{name, collection}}, environments...)}
}

func postmanDescribed(o obj, description string) obj {
	if description != "" {
		o = append(o, field{"description", description})
	}
	return o
}

func postmanCollection(source *Source, c content, r *report) obj {
	entity := source.collectionEntity()
	info := postmanDescribed(obj{{"_postman_id", lowerID(c.manifest.ID)}, {"name", c.manifest.Name}}, c.manifest.Description)
	collection := obj{
		{"info", append(info, field{"schema", postmanSchema})},
		{"item", postmanItems(nil, source, c, r)},
	}
	if c.manifest.Auth.Type == model.AuthNone {
		collection = append(collection, field{"auth", postmanNoAuth})
	}
	var vars []any
	for _, b := range r.foreignBindings(c.manifest.Variables, entity, "collection", true, true) {
		v := obj{
			{"key", b.Name},
			{"value", r.translate(literalValue(b), doubleBraceDialect, entity, "collection variable “"+b.Name+"”", nil)},
			{"type", "string"},
		}
		if !b.Enabled {
			v = append(v, field{"disabled", true})
		}
		vars = append(vars, postmanDescribed(v, b.Description))
	}
	if len(vars) > 0 {
		collection = append(collection, field{"variable", vars})
	}
	return collection
}

func postmanItems(parent *model.ID, source *Source, c content, r *report) []any {
	items := []any{}
	for _, n := range source.children(parent) {
		id := n.ID()
		if n.Request != nil {
			items = append(items, postmanRequest(c.requests[id], r))
			continue
		}
		folder := c.folders[id]
		item := postmanDescribed(obj{{"id", lowerID(id)}, {"name", folder.Name}}, folder.Description)
		item = append(item, field{"item", postmanItems(&id, source, c, r)})
		if folder.Auth.Type == model.AuthNone {
			item = append(item, field{"auth", postmanNoAuth})
		}
		items = append(items, item)
	}
	return items
}

// postmanText translates one field; encodeName is nil for text that is not a query component.
func postmanText(r *report, entity Entity, value, fieldName string, encodeName *bool) string {
	var transform func(string) string
	if encodeName != nil {
		transform = func(s string) string { return model.EncodeQueryComponent(s, *encodeName) }
	}
	return r.translate(value, doubleBraceDialect, entity, fieldName, transform)
}

var (
	asQueryName  = true
	asQueryValue = false
)

func postmanRequest(document model.RequestDocument, r *report) obj {
	http := document.HTTP
	entity := newEntity(KindRequest, document.ID, document.Name)
	text := func(value, fieldName string) string { return postmanText(r, entity, value, fieldName, nil) }

	headers := []any{}
	for i, row := range http.Headers {
		header := obj{
			{"key", text(row.Name, "header "+strconv.Itoa(i+1))},
			{"value", text(row.Value, "header "+strconv.Itoa(i+1)+" “"+row.Name+"”")},
			{"type", "text"},
		}
		if !row.Enabled {
			header = append(header, field{"disabled", true})
		}
		headers = append(headers, header)
	}

	var body obj
	if http.Body.Type == model.BodyText {
		language := bodyLanguage(http.Body.ContentType)
		body = obj{
			{"mode", "raw"},
			{"raw", text(http.Body.Text, "body")},
			{"options", obj{{"raw", obj{{"language", language}}}}},
		}
		if _, has := contentTypeHeader(http); !has && impliedTypeDiffers(language, http.Body.ContentType) {
			headers = append(headers, obj{{"key", "Content-Type"}, {"value", http.Body.ContentType}, {"type", "text"}})
			r.add("content-type-header", Info, entity, "body",
				"Postman sets the content type from the body's language, so “"+http.Body.ContentType+"” is written as a Content-Type header.")
		}
	}
	request := obj{{"method", http.Method}, {"header", headers}}
	if body != nil {
		request = append(request, field{"body", body})
	}
	request = append(request, field{"url", postmanURL(http, entity, r)})
	if document.Auth.Type == model.AuthNone {
		request = append(request, field{"auth", postmanNoAuth})
	}
	return obj{
		{"id", lowerID(document.ID)},
		{"name", document.Name},
		{"request", postmanDescribed(request, document.Description)},
		{"response", []any{}},
	}
}

// postmanURL is the URL object, with raw and the structured parts built from the same strings so they agree.
func postmanURL(http model.HTTPRequest, entity Entity, r *report) obj {
	written := postmanText(r, entity, http.URL, "URL", nil)
	var query []any
	var sent []string

	beforeFragment, fragment, hasFragment := strings.Cut(written, "#")
	rest, typedQuery, hasQuery := strings.Cut(beforeFragment, "?")
	// A query string typed into the URL is sent first by Tavo; Postman lists it as rows.
	if hasQuery {
		for pair := range strings.SplitSeq(typedQuery, "&") {
			if pair == "" {
				continue
			}
			key, value, hasValue := strings.Cut(pair, "=")
			var written any
			if hasValue {
				written = value
			}
			query = append(query, obj{{"key", key}, {"value", written}})
		}
	}
	for i, row := range http.Query {
		if row.Name == "" && row.Value == "" {
			continue
		}
		name := postmanText(r, entity, row.Name, "query parameter "+strconv.Itoa(i+1), &asQueryName)
		value := postmanText(r, entity, row.Value, "query parameter "+strconv.Itoa(i+1)+" “"+row.Name+"”", &asQueryValue)
		item := obj{{"key", name}, {"value", value}}
		if row.Enabled {
			sent = append(sent, name+"="+value)
		} else {
			item = append(item, field{"disabled", true})
		}
		query = append(query, item)
	}

	url := obj{{"raw", appendQuery(written, sent)}}
	if scheme, after, ok := strings.Cut(rest, "://"); ok {
		url = append(url, field{"protocol", scheme})
		rest = after
	}
	authority, path, hasPath := strings.Cut(rest, "/")
	port := ""
	if colon := strings.LastIndexByte(authority, ':'); colon >= 0 {
		digits := authority[colon+1:]
		if digits != "" && !strings.ContainsFunc(digits, func(c rune) bool { return c < '0' || c > '9' }) {
			port, authority = digits, authority[:colon]
		}
	}
	if authority != "" {
		url = append(url, field{"host", list(strings.Split(authority, "."))})
	}
	if port != "" {
		url = append(url, field{"port", port})
	}
	if hasPath {
		url = append(url, field{"path", list(strings.Split(path, "/"))})
	}
	if len(query) > 0 {
		url = append(url, field{"query", query})
	}
	if hasFragment {
		url = append(url, field{"hash", fragment})
	}
	return url
}

func postmanEnvironment(environment model.EnvironmentDocument, r *report) obj {
	entity := newEntity(KindEnvironment, environment.ID, environment.Name)
	r.reviewForeignEnvironment(environment)
	values := []any{}
	for _, b := range r.foreignBindings(environment.Variables, entity, "environment", true, false) {
		kind := "default"
		if b.Secret {
			kind = "secret"
		}
		values = append(values, obj{
			{"key", b.Name},
			{"value", r.translate(literalValue(b), doubleBraceDialect, entity, "environment variable “"+b.Name+"”", nil)},
			{"type", kind},
			{"enabled", b.Enabled},
		})
	}
	return obj{
		{"id", lowerID(environment.ID)},
		{"name", environment.Name},
		{"values", values},
		{"_postman_variable_scope", "environment"},
	}
}

// bodyLanguage is the raw-body language Postman and Bruno select from a content type.
func bodyLanguage(contentType string) string {
	lower := strings.ToLower(contentType)
	for _, language := range []string{"json", "xml", "html", "javascript"} {
		if strings.Contains(lower, language) {
			return language
		}
	}
	return "text"
}

// languageContentType is the content type an application sends for a body language.
func languageContentType(language string) string {
	switch language {
	case "json", "xml", "javascript":
		return "application/" + language
	case "html":
		return "text/html"
	case "sparql":
		return "application/sparql-query"
	}
	return "text/plain"
}

func impliedTypeDiffers(language, contentType string) bool {
	return contentType != "" && !strings.EqualFold(contentType, languageContentType(language))
}
