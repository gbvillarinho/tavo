package interchange

import (
	"cmp"
	"context"
	"errors"
	"math"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
)

// Bruno collection folders, in both layouts Bruno 4.4.0 reads and writes (verified with fixtures generated
// by Bruno's own @usebruno/filestore, see scripts/interop/bruno-fixtures.js):
//   - classic: bruno.json, collection.bru, folder.bru, request .bru files, environments/*.bru;
//   - OpenCollection 1.0.0: opencollection.yml, folder.yml, request .yml files, environments/*.yml.
//
// Bruno lists folders before requests, each ordered by seq. Environments are named after their file.
type brunoReader struct {
	root   string
	report *report
}

func (b brunoReader) read(relative string) (string, error) {
	return readImportFile(filepath.Join(b.root, filepath.FromSlash(relative)))
}

func (b brunoReader) yaml(relative string) (*node, error) {
	text, err := b.read(relative)
	if err != nil {
		return nil, err
	}
	value, err := parseDocument(text)
	if e, ok := errors.AsType[*ImportError](err); ok && e.Kind == ImportMalformed {
		return nil, malformed(relative + ": " + e.Reason)
	}
	return value, err
}

func (b brunoReader) bru(relative string) (bruFile, error) {
	text, err := b.read(relative)
	if err != nil {
		return nil, err
	}
	return parseBru(text, relative)
}

func (b brunoReader) text(value string, entity Entity, fieldName string) string {
	return b.report.doubleBrace(value, entity, fieldName)
}

func (b brunoReader) bruRows(rows []bruRow, entity Entity) []model.KeyValue {
	out := []model.KeyValue{}
	for _, row := range rows {
		out = append(out, model.KeyValue{Name: b.text(row.name, entity, "value"), Value: b.text(row.value, entity, "value"), Enabled: row.enabled})
	}
	return out
}

type orderedNode struct {
	seq  int
	name string
	node draftNode
}

func sortedNodes(nodes []orderedNode) []draftNode {
	slices.SortStableFunc(nodes, func(a, b orderedNode) int {
		return cmp.Or(cmp.Compare(a.seq, b.seq), naturalCompare(a.name, b.name))
	})
	out := make([]draftNode, len(nodes))
	for i, n := range nodes {
		out[i] = n.node
	}
	return out
}

func brunoCollectionDraft(ctx context.Context, root string, r *report) (*draft, error) {
	b := brunoReader{root, r}
	isYAML := exists(filepath.Join(root, "opencollection.yml")) || exists(filepath.Join(root, "opencollection.yaml"))
	title := "Bruno collection (.bru)"
	if isYAML {
		title = "Bruno OpenCollection 1.0.0"
	}
	d := newDraft(filepath.Base(root), title)
	collection := newEntity(KindCollection, model.NewID(), d.name)
	files, folders, err := listDirectory(ctx, root, r, collection)
	if err != nil {
		return nil, err
	}

	if isYAML {
		name := "opencollection.yaml"
		if slices.Contains(files, "opencollection.yml") {
			name = "opencollection.yml"
		}
		document, err := b.yaml(name)
		if err != nil {
			return nil, err
		}
		if version, ok := document.get("opencollection").scalar(); ok && !strings.HasPrefix(version, "1.") {
			return nil, unsupported("OpenCollection " + version + " is not supported; Tavo reads version 1.0.0.")
		}
		d.name = document.get("info").get("name").textOr(d.name)
		d.description = description(document.get("docs"))
		settings := document.get("request")
		d.headers = b.headers(settings.get("headers"), collection)
		d.auth = brunoAuth(settings.get("auth"), noAuth)
		d.variables, _ = b.variables(settings.get("variables"), collection, "collection")
		if settings.has("scripts") {
			r.scripts(collection)
		}
	} else {
		if slices.Contains(files, "bruno.json") {
			text, err := b.read("bruno.json")
			if err != nil {
				return nil, err
			}
			config, err := parseDocument(text)
			if err != nil {
				return nil, err
			}
			d.name = config.get("name").textOr(d.name)
			if kind, ok := config.get("type").str(); ok && kind != "collection" {
				return nil, unsupported("This bruno.json describes a " + kind + ", not a collection.")
			}
		}
		if slices.Contains(files, "collection.bru") {
			blocks, err := b.bru("collection.bru")
			if err != nil {
				return nil, err
			}
			d.description, _ = blocks.text("docs")
			d.headers = b.bruRows(blocks.rows("headers"), collection)
			mode, ok := blocks.value("auth", "mode")
			if !ok {
				mode = "none"
			}
			d.auth = b.bruAuth(blocks, mode, collection)
			for _, row := range blocks.rows("vars:pre-request") {
				v := binding(row.name, b.text(row.value, collection, "value"))
				v.Enabled = row.enabled
				d.variables = append(d.variables, v)
			}
			if blocks.hasPrefix("script:") || blocks.has("tests") {
				r.scripts(collection)
			}
			if blocks.has("vars:post-response") {
				r.add("response-variables", Lossy, collection, "variables", "Variables set from responses are not imported.")
			}
		}
	}

	// Environments are read only from environments/, by file name.
	suffix := ".bru"
	if isYAML {
		suffix = ".yml"
	}
	for _, file := range files {
		name, inside := strings.CutPrefix(file, "environments/")
		if !inside || strings.Contains(name, "/") || !strings.HasSuffix(name, suffix) {
			continue
		}
		name = strings.TrimSuffix(name, suffix)
		environment := newEnvironment(name)
		entity := newEntity(KindEnvironment, environment.ID, name)
		if isYAML {
			document, err := b.yaml(file)
			if err != nil {
				return nil, err
			}
			bindings, secrets := b.variables(document.get("variables"), entity, "environment")
			environment.Variables = append(environment.Variables, bindings...)
			for id := range secrets {
				d.declaredSecrets[id] = true
			}
		} else {
			blocks, err := b.bru(file)
			if err != nil {
				return nil, err
			}
			for _, row := range blocks.rows("vars") {
				v := binding(row.name, b.text(row.value, entity, "value"))
				v.Enabled = row.enabled
				environment.Variables = append(environment.Variables, v)
			}
			// Secret values live in Bruno's app storage, never in the file: they become secrets without a value.
			for _, secret := range blocks.list("vars:secret") {
				v := binding(secret, "")
				v.Secret = true
				environment.Variables = append(environment.Variables, v)
			}
		}
		d.environments = append(d.environments, environment)
	}
	slices.SortStableFunc(d.environments, func(a, b model.EnvironmentDocument) int { return naturalCompare(a.Name, b.Name) })

	var items func(directory string) ([]draftNode, error)
	items = func(directory string) ([]draftNode, error) {
		var folderNodes, requestNodes []orderedNode
		inDirectory := func(p string) bool {
			parent := path.Dir(p)
			return parent == directory || directory == "" && parent == "."
		}
		for _, folder := range folders {
			if !inDirectory(folder) || directory == "" && folder == "environments" {
				continue
			}
			n, seq, err := b.folder(folder, files, isYAML)
			if err != nil {
				return nil, err
			}
			if n.items, err = items(folder); err != nil {
				return nil, err
			}
			folderNodes = append(folderNodes, orderedNode{seq, n.name, draftNode{folder: n}})
		}
		for _, file := range files {
			if !inDirectory(file) {
				continue
			}
			name := path.Base(file)
			isRequest := strings.HasSuffix(name, suffix) || isYAML && strings.HasSuffix(name, ".yaml")
			switch name {
			case "folder.yml", "folder.bru", "collection.bru", "opencollection.yml", "opencollection.yaml":
				isRequest = false
			}
			if !isRequest {
				continue
			}
			read := b.bruRequest
			if isYAML {
				read = b.yamlRequest
			}
			request, seq, err := read(file)
			if err != nil {
				return nil, err
			}
			if request != nil {
				requestNodes = append(requestNodes, orderedNode{seq, request.name, draftNode{request: request}})
			}
		}
		return append(sortedNodes(folderNodes), sortedNodes(requestNodes)...), nil
	}
	d.items, err = items("")
	return d, err
}

// folder reads one folder's settings; its items are read by the caller.
func (b brunoReader) folder(relative string, files []string, isYAML bool) (*draftFolder, int, error) {
	folder := newDraftFolder(path.Base(relative))
	entity := newEntity(KindFolder, folder.id, folder.name)
	seq := math.MaxInt
	metadata := relative + "/folder.bru"
	if isYAML {
		metadata = relative + "/folder.yml"
	}
	if !slices.Contains(files, metadata) {
		return folder, seq, nil
	}
	if isYAML {
		document, err := b.yaml(metadata)
		if err != nil {
			return nil, 0, err
		}
		folder.name = document.get("info").get("name").textOr(folder.name)
		if s, ok := document.get("info").get("seq").integer(); ok {
			seq = s
		}
		folder.description = description(document.get("docs"))
		settings := document.get("request")
		folder.headers = b.headers(settings.get("headers"), entity)
		folder.auth = brunoAuth(settings.get("auth"), inheritAuth)
		if len(settings.get("variables").array()) > 0 {
			b.report.folderVariables(entity)
		}
		if settings.has("scripts") {
			b.report.scripts(entity)
		}
		return folder, seq, nil
	}
	blocks, err := b.bru(metadata)
	if err != nil {
		return nil, 0, err
	}
	if name, ok := blocks.value("meta", "name"); ok {
		folder.name = name
	}
	seq = blocks.seq()
	folder.description, _ = blocks.text("docs")
	folder.headers = b.bruRows(blocks.rows("headers"), entity)
	mode, ok := blocks.value("auth", "mode")
	if !ok {
		mode = "inherit"
	}
	folder.auth = b.bruAuth(blocks, mode, entity)
	if len(blocks.rows("vars:pre-request")) > 0 {
		b.report.folderVariables(entity)
	}
	if blocks.hasPrefix("script:") || blocks.has("tests") {
		b.report.scripts(entity)
	}
	return folder, seq, nil
}

// OpenCollection YAML

func (b brunoReader) headers(value *node, entity Entity) []model.KeyValue {
	out := []model.KeyValue{}
	for _, h := range value.array() {
		if name, ok := h.get("name").scalar(); ok {
			out = append(out, model.KeyValue{
				Name: b.text(name, entity, "header"), Value: b.text(h.get("value").scalarText(), entity, "header “"+name+"”"),
				Enabled: !h.get("disabled").isTrue(),
			})
		}
	}
	return out
}

// variables returns the bindings and the ids of those marked secret (whose values Bruno keeps outside the
// file).
func (b brunoReader) variables(value *node, entity Entity, scope string) ([]model.VariableBinding, map[model.ID]bool) {
	secrets := map[model.ID]bool{}
	var out []model.VariableBinding
	for _, item := range value.array() {
		name, ok := item.get("name").scalar()
		if !ok {
			continue
		}
		var v model.VariableBinding
		if item.get("secret").isTrue() {
			literal, has := item.get("value").scalar()
			v = binding(name, literal)
			v.Secret = !has
			secrets[v.ID] = true
		} else {
			// A typed value is {type, data}.
			raw, ok := item.get("value").scalar()
			if !ok {
				raw = item.get("value").get("data").scalarText()
			}
			v = binding(name, b.text(raw, entity, scope+" variable “"+name+"”"))
		}
		v.Enabled = !item.get("disabled").isTrue()
		v.Description = description(item.get("description"))
		out = append(out, v)
	}
	return out, secrets
}

func brunoAuth(value *node, missing importedAuth) importedAuth {
	if value == nil {
		return missing
	}
	if value.asString() == "inherit" {
		return inheritAuth
	}
	kind, ok := value.get("type").str()
	if !ok {
		return missing
	}
	text := func(key string) string { return value.get(key).scalarText() }
	switch kind {
	case "none":
		return noAuth
	case "inherit":
		return inheritAuth
	case "bearer":
		return bearer(text("token"), "Bearer")
	case "basic":
		return basic(text("username"), text("password"))
	case "apikey":
		placement := value.get("placement").asString()
		return apiKey(text("key"), text("value"), placement == "query" || placement == "queryparams")
	}
	return unsupportedAuth(kind)
}

func (b brunoReader) yamlRequest(file string) (*draftRequest, int, error) {
	document, err := b.yaml(file)
	if err != nil {
		return nil, 0, err
	}
	info := document.get("info")
	kind := "http"
	if t, ok := info.get("type").str(); ok {
		kind = t
	}
	request := newDraftRequest(info.get("name").textOr(strings.TrimSuffix(path.Base(file), path.Ext(file))))
	entity := newEntity(KindRequest, request.id, request.name)
	var section *node
	if kind == "http" || kind == "graphql" {
		section = document.get(kind)
	}
	if section == nil {
		b.report.add("protocol-unsupported", Lossy, entity, file, kind+" requests are not supported yet, so this request was not imported.")
		return nil, 0, nil
	}
	request.description = description(document.get("docs"))
	if request.description == "" {
		request.description = description(info.get("description"))
	}
	method := "GET"
	if kind == "graphql" {
		method = "POST"
	}
	request.http.Method = section.get("method").textOr(method)
	request.http.Headers = b.headers(section.get("headers"), entity)
	request.auth = brunoAuth(section.get("auth"), noAuth)
	url := b.text(section.get("url").scalarText(), entity, "URL")
	var query []model.KeyValue
	var pathValues []pathValue
	for _, param := range section.get("params").array() {
		name, value := param.get("name").scalarText(), param.get("value").scalarText()
		switch t, ok := param.get("type").str(); {
		case !ok || t == "query":
			query = append(query, model.KeyValue{Name: b.text(name, entity, "value"), Value: b.text(value, entity, "value"), Enabled: !param.get("disabled").isTrue()})
		case t == "path":
			pathValues = append(pathValues, pathValue{name, b.text(value, entity, "value")})
		}
	}
	b.setURL(url, query, pathValues, &request.http, entity)

	body := section.get("body")
	if kind == "graphql" {
		request.http.Body = graphQLBody(b.text(body.get("query").scalarText(), entity, "body"), b.text(body.get("variables").scalarText(), entity, "body"))
	} else if mode, ok := body.get("type").str(); ok {
		switch mode {
		case "json", "text", "xml", "sparql":
			request.http.Body = textBody(b.text(body.get("data").scalarText(), entity, "body"), languageContentType(mode))
		case "form-urlencoded":
			var fields []model.KeyValue
			for _, f := range body.get("data").array() {
				fields = append(fields, model.KeyValue{
					Name: b.text(f.get("name").scalarText(), entity, "value"), Value: b.text(f.get("value").scalarText(), entity, "value"),
					Enabled: !f.get("disabled").isTrue(),
				})
			}
			request.http.Body = b.report.formBody(fields, entity)
		case "multipart-form":
			b.report.unsupportedBody("Multipart form", entity)
		case "file":
			b.report.unsupportedBody("File", entity)
		case "none":
		default:
			b.report.unsupportedBody("“"+mode+"”", entity)
		}
	}
	runtime := document.get("runtime")
	if runtime.has("scripts") {
		b.report.scripts(entity)
	}
	if runtime.has("assertions") {
		b.report.scripts(entity, "Assertions")
	}
	if runtime.has("variables") || runtime.has("actions") {
		b.report.add("request-variables", Lossy, entity, "variables", "Request variables are not imported.")
	}
	if len(document.get("examples").array()) > 0 {
		b.report.add("saved-responses", Info, entity, "examples", "Saved examples are not imported.")
	}
	seq, ok := info.get("seq").integer()
	if !ok {
		seq = math.MaxInt
	}
	return request, seq, nil
}

// setURL keeps the query rows from params (which has the disabled ones) when its enabled rows match the
// URL; otherwise the URL wins, because Bruno sends it as written.
func (b brunoReader) setURL(url string, query []model.KeyValue, pathValues []pathValue, http *model.HTTPRequest, entity Entity) {
	base, urlQuery := splitQuery(url)
	var enabled, disabled []model.KeyValue
	for _, row := range query {
		if row.Enabled {
			enabled = append(enabled, row)
		} else {
			disabled = append(disabled, row)
		}
	}
	http.URL = b.report.substitutePathVariables(base, pathValues, entity)
	if slices.Equal(enabled, urlQuery) {
		http.Query = query
	} else {
		http.Query = append(urlQuery, disabled...)
	}
}

// Classic .bru

var bruMethods = []string{"get", "post", "put", "delete", "patch", "options", "head", "connect", "trace"}

func (b brunoReader) bruRequest(file string) (*draftRequest, int, error) {
	blocks, err := b.bru(file)
	if err != nil {
		return nil, 0, err
	}
	kind, ok := blocks.value("meta", "type")
	if !ok {
		kind = "http"
	}
	name, ok := blocks.value("meta", "name")
	if !ok {
		name = strings.TrimSuffix(path.Base(file), path.Ext(file))
	}
	request := newDraftRequest(name)
	entity := newEntity(KindRequest, request.id, request.name)
	if kind != "http" && kind != "graphql" {
		b.report.add("protocol-unsupported", Lossy, entity, file, kind+" requests are not supported yet, so this request was not imported.")
		return nil, 0, nil
	}
	index := slices.IndexFunc(bruMethods, blocks.has)
	if index < 0 {
		b.report.add("unreadable-request", Lossy, entity, file, "The file has no method block, so it was not imported.")
		return nil, 0, nil
	}
	method := bruMethods[index]
	request.http.Method = strings.ToUpper(method)
	request.description, _ = blocks.text("docs")
	request.http.Headers = b.bruRows(blocks.rows("headers"), entity)
	option := func(key, fallback string) string {
		if v, ok := blocks.value(method, key); ok {
			return v
		}
		return fallback
	}
	request.auth = b.bruAuth(blocks, option("auth", "none"), entity)
	url := b.text(option("url", ""), entity, "URL")
	query := b.bruRows(blocks.rows("params:query"), entity)
	var pathValues []pathValue
	for _, row := range blocks.rows("params:path") {
		pathValues = append(pathValues, pathValue{row.name, b.text(row.value, entity, "value")})
	}
	b.setURL(url, query, pathValues, &request.http, entity)

	content := func(block string) string {
		text, _ := blocks.text(block)
		return b.text(text, entity, "body")
	}
	switch mode := option("body", "none"); mode {
	case "none":
	case "json", "text", "xml", "sparql":
		request.http.Body = textBody(content("body:"+mode), languageContentType(mode))
	case "formUrlEncoded":
		request.http.Body = b.report.formBody(b.bruRows(blocks.rows("body:form-urlencoded"), entity), entity)
	case "graphql":
		request.http.Body = graphQLBody(content("body:graphql"), content("body:graphql:vars"))
		b.report.add("graphql-as-json", Info, entity, "body", "The GraphQL query became the JSON body it is sent as.")
	case "multipartForm":
		b.report.unsupportedBody("Multipart form", entity)
	case "file":
		b.report.unsupportedBody("File", entity)
	default:
		b.report.unsupportedBody("“"+mode+"”", entity)
	}
	if blocks.hasPrefix("script:") || blocks.has("tests") {
		b.report.scripts(entity)
	}
	if blocks.has("assert") {
		b.report.scripts(entity, "Assertions")
	}
	if blocks.hasPrefix("vars:") {
		b.report.add("request-variables", Lossy, entity, "variables", "Request variables are not imported.")
	}
	if blocks.hasPrefix("example") {
		b.report.add("saved-responses", Info, entity, "examples", "Saved examples are not imported.")
	}
	return request, blocks.seq(), nil
}

func (b brunoReader) bruAuth(blocks bruFile, mode string, entity Entity) importedAuth {
	value := func(key string) string {
		v, _ := blocks.value("auth:"+mode, key)
		return b.text(v, entity, "authentication")
	}
	switch mode {
	case "none":
		return noAuth
	case "inherit":
		return inheritAuth
	case "bearer":
		return bearer(value("token"), "Bearer")
	case "basic":
		return basic(value("username"), value("password"))
	case "apikey":
		return apiKey(value("key"), value("value"), value("placement") == "queryparams")
	}
	return unsupportedAuth(mode)
}

// bruFile is the blocks of a .bru file: "name { key: value }" dictionaries (with ~ for disabled rows and
// ”' multi-line values), "name { text }" text blocks indented by two spaces, and "name [ items ]" lists.
type bruFile []bruBlock

type bruBlock struct {
	name   string
	lines  []string
	isList bool
}

type bruRow struct {
	name, value string
	enabled     bool
}

func parseBru(text, file string) (bruFile, error) {
	lines := strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n")
	var blocks bruFile
	for index := 0; index < len(lines); {
		line := trimSpaces(lines[index])
		index++
		if line == "" {
			continue
		}
		isList := strings.HasSuffix(line, " [")
		if !isList && !strings.HasSuffix(line, " {") {
			return nil, malformed(file + ": unexpected text on line " + strconv.Itoa(index) + ".")
		}
		block := bruBlock{name: trimSpaces(line[:len(line)-2]), isList: isList}
		end := "}"
		if isList {
			end = "]"
		}
		closed := false
		for index < len(lines) && !closed {
			current := lines[index]
			index++
			if closed = current == end; !closed {
				block.lines = append(block.lines, current)
			}
		}
		if !closed {
			return nil, malformed(file + ": the block “" + block.name + "” is not closed.")
		}
		blocks = append(blocks, block)
	}
	return blocks, nil
}

func (f bruFile) find(name string) (bruBlock, bool) {
	i := slices.IndexFunc(f, func(b bruBlock) bool { return b.name == name })
	if i < 0 {
		return bruBlock{}, false
	}
	return f[i], true
}

func (f bruFile) has(name string) bool { _, ok := f.find(name); return ok }

func (f bruFile) hasPrefix(prefix string) bool {
	return slices.ContainsFunc(f, func(b bruBlock) bool { return strings.HasPrefix(b.name, prefix) })
}

// text is a text block's content with its two-space indentation removed.
func (f bruFile) text(name string) (string, bool) {
	block, ok := f.find(name)
	if !ok {
		return "", false
	}
	lines := make([]string, len(block.lines))
	for i, line := range block.lines {
		lines[i] = strings.TrimPrefix(line, "  ")
	}
	return strings.Trim(strings.Join(lines, "\n"), "\r\n"), true
}

func (f bruFile) rows(name string) []bruRow {
	block, _ := f.find(name)
	var rows []bruRow
	for index := 0; index < len(block.lines); {
		line := trimSpaces(block.lines[index])
		index++
		key, value, found := strings.Cut(line, ":")
		if !found {
			continue
		}
		key, value = trimSpaces(key), trimSpaces(value)
		key, disabled := strings.CutPrefix(key, "~")
		if value == "'''" {
			// A multi-line value, closed by a line with only '''; content is indented by four spaces.
			var parts []string
			for ; index < len(block.lines) && trimSpaces(block.lines[index]) != "'''"; index++ {
				part, indented := strings.CutPrefix(block.lines[index], "    ")
				if !indented {
					part = trimSpaces(part)
				}
				parts = append(parts, part)
			}
			index++
			value = strings.Join(parts, "\n")
		}
		rows = append(rows, bruRow{key, value, !disabled})
	}
	return rows
}

func (f bruFile) value(block, key string) (string, bool) {
	for _, row := range f.rows(block) {
		if row.name == key && row.enabled {
			return row.value, true
		}
	}
	return "", false
}

func (f bruFile) seq() int {
	v, _ := f.value("meta", "seq")
	if seq, err := strconv.Atoi(v); err == nil {
		return seq
	}
	return math.MaxInt
}

func (f bruFile) list(name string) []string {
	var out []string
	for _, block := range f {
		if block.name != name || !block.isList {
			continue
		}
		for _, line := range block.lines {
			for item := range strings.SplitSeq(line, ",") {
				if item = trimSpaces(item); item != "" {
					out = append(out, item)
				}
			}
		}
		break
	}
	return out
}
