package interchange

import (
	"errors"
	"slices"
	"strconv"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
)

// computedHeaders are set by the HTTP stack itself, so recorded ones are dropped.
var computedHeaders = map[string]bool{"host": true, "content-length": true, "connection": true, "transfer-encoding": true, "keep-alive": true, "upgrade": true}

// harDraft reads a HAR 1.2 (or 1.1) log: each entry's request becomes a request, in log order. Recorded
// values are literal, so {{ is escaped. Responses and timings are not imported.
func harDraft(log *node, name string, r *report) (*draft, error) {
	version := log.get("version").textOr("1.2")
	if !strings.HasPrefix(version, "1.") {
		return nil, unsupported("HAR " + version + " is not supported. Tavo imports HAR 1.2.")
	}
	d := newDraft(name, "HAR "+version)
	collection := newEntity(KindCollection, model.NewID(), name)
	entries := log.get("entries").array()
	if len(entries) == 0 {
		return nil, unsupported("The HAR file has no requests.")
	}
	for _, entry := range entries {
		source := entry.get("request")
		rawURL, ok := source.get("url").scalar()
		if !ok {
			continue
		}
		method := source.get("method").textOr("GET")
		base, query := splitQuery(rawURL)
		request := newDraftRequest(method + " " + requestPath(base))
		request.http.Method = method
		request.http.URL = escapeLiteral(base)
		entity := newEntity(KindRequest, request.id, request.name)
		request.auth = noAuth
		// The raw query keeps the recorded encoding and order; queryString is decoded.
		for _, q := range query {
			request.http.Query = append(request.http.Query, row(escapeLiteral(q.Name), escapeLiteral(q.Value)))
		}
		var dropped []string
		for _, header := range source.get("headers").array() {
			headerName, ok := header.get("name").scalar()
			if !ok {
				continue
			}
			if strings.HasPrefix(headerName, ":") || computedHeaders[strings.ToLower(headerName)] {
				if !slices.Contains(dropped, headerName) {
					dropped = append(dropped, headerName)
				}
				continue
			}
			request.http.Headers = append(request.http.Headers, row(headerName, escapeLiteral(header.get("value").scalarText())))
		}
		if len(dropped) > 0 {
			r.add("computed-headers", Info, entity, "headers",
				"Headers that the HTTP stack sets itself were left out: "+strings.Join(dropped, ", ")+".")
		}
		if postData := source.get("postData"); postData != nil {
			mimeType := postData.get("mimeType").scalarText()
			params := postData.get("params").array()
			if text, ok := postData.get("text").scalar(); ok {
				request.http.Body = textBody(escapeLiteral(text), mimeType)
			} else if len(params) > 0 {
				if strings.HasPrefix(mimeType, "multipart/") || slices.ContainsFunc(params, func(p *node) bool { return p.has("fileName") }) {
					r.unsupportedBody("Multipart form", entity)
				} else {
					var fields []model.KeyValue
					for _, p := range params {
						fields = append(fields, row(escapeLiteral(p.get("name").scalarText()), escapeLiteral(p.get("value").scalarText())))
					}
					request.http.Body = r.formBody(fields, entity)
				}
			}
		}
		d.items = append(d.items, draftNode{request: request})
	}
	r.add("har-responses", Info, collection, "", "Only requests are imported; recorded responses, cookies and timings are not.")
	return d, nil
}

// Tavo's own collection folders and environment files. The collection is read with the same loader that
// opens collections, so its validation (schema version, unknown content, links, duplicate ids) applies.

func nativeAuth(auth model.Auth) importedAuth {
	if auth.Type == model.AuthNone {
		return noAuth
	}
	return inheritAuth
}

func nativeCollection(root string, r *report) (*draft, error) {
	snapshot, _, err := storage.ReadSnapshot(root)
	if err != nil {
		return nil, unreadable(err.Error())
	}
	manifest := snapshot.Manifest
	d := newDraft(manifest.Name, "Tavo collection (schema "+strconv.Itoa(model.SupportedSchemaVersion)+")")
	d.collectionID = &manifest.ID
	d.description = manifest.Description
	d.variables = manifest.Variables
	d.auth = nativeAuth(manifest.Auth)
	collection := newEntity(KindCollection, manifest.ID, manifest.Name)
	for _, issue := range snapshot.Issues {
		r.add("file-skipped", Lossy, collection, issue.Path, "Not imported: "+issue.Message)
	}
	// skipped reports a restriction and whether the file has to be left out.
	skipped := func(restriction *storage.Restriction, entity Entity, path string) bool {
		if restriction == nil {
			return false
		}
		switch restriction.Kind {
		case "unsupportedContent":
			r.add("unknown-content", Lossy, entity, path,
				"The file has content this version of Tavo doesn't understand ("+strings.Join(restriction.Keys, ", ")+"); that part is not imported.")
			return false
		case "duplicateID":
			r.add("duplicate-id", Lossy, entity, path, "Another file has the same id, so this one was skipped.")
		default:
			r.add("link-skipped", Lossy, entity, path, "This is a symbolic link; Tavo doesn't follow links during import, so it was skipped.")
		}
		return true
	}
	skipped(snapshot.ManifestRestriction, collection, storage.ManifestName)
	var nodes func(parent *model.ID) []draftNode
	nodes = func(parent *model.ID) []draftNode {
		var out []draftNode
		for _, child := range snapshot.Children(parent) {
			if entry := child.Folder; entry != nil {
				if skipped(entry.Restriction, newEntity(KindFolder, entry.ID(), entry.Manifest.Name), entry.RelativePath) {
					continue
				}
				id := entry.ID()
				out = append(out, draftNode{folder: &draftFolder{
					id: id, name: entry.Manifest.Name, description: entry.Manifest.Description,
					auth: nativeAuth(entry.Manifest.Auth), items: nodes(&id),
				}})
				continue
			}
			entry := child.Request
			document := entry.Document
			if skipped(entry.Restriction, newEntity(KindRequest, entry.ID(), document.Name), entry.RelativePath) {
				continue
			}
			out = append(out, draftNode{request: &draftRequest{
				id: document.ID, name: document.Name, description: document.Description, auth: nativeAuth(document.Auth), http: document.HTTP,
			}})
		}
		return out
	}
	d.items = nodes(nil)
	for _, entry := range snapshot.Environments {
		if !skipped(entry.Restriction, newEntity(KindEnvironment, entry.ID(), entry.Document.Name), entry.RelativePath) {
			d.environments = append(d.environments, entry.Document)
		}
	}
	return d, nil
}

func nativeEnvironment(data []byte, r *report) (*draft, error) {
	environment, unknown, err := model.ReadEnvironment(data)
	if newer, ok := errors.AsType[*model.NewerSchemaError](err); ok {
		return nil, unsupported("This environment uses schema " + strconv.Itoa(newer.Version) + ", which is newer than this version of Tavo supports.")
	}
	if err != nil {
		return nil, malformed(err.Error())
	}
	d := newDraft(environment.Name, "Tavo environment (schema "+strconv.Itoa(model.SupportedSchemaVersion)+")")
	d.environments = []model.EnvironmentDocument{environment}
	if len(unknown) > 0 {
		r.add("unknown-content", Lossy, newEntity(KindEnvironment, environment.ID, environment.Name), "",
			"The file has content this version of Tavo doesn't understand ("+strings.Join(unknown, ", ")+"); that part is not imported.")
	}
	return d, nil
}
