// Package model holds Tavo's documents: collections, folders, requests, environments and variables,
// and their canonical file format (file.go). The structs use plain JSON tags for the app's bindings; the
// on-disk format is written and read by the functions in file.go, never by encoding/json directly.
package model

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/gbvillarinho/tavo/internal/template"
)

// SupportedSchemaVersion is the schema version this build reads and writes. Files with a higher version
// are never rewritten.
const SupportedSchemaVersion = 1

// Version is reported by the app, the CLI and the default User-Agent.
const Version = "0.1.0"

// CollectionManifest is collection.json at the collection root.
type CollectionManifest struct {
	ID   ID     `json:"id"`
	Name string `json:"name"`
	Auth Auth   `json:"auth"`
	// Variables are collection-wide, the lowest shared scope (below the selected environment).
	Variables   []VariableBinding `json:"variables"`
	Description string            `json:"description"`
}

// FolderManifest is folder.json inside a folder directory. The directory's position defines the parent.
type FolderManifest struct {
	ID          ID     `json:"id"`
	Name        string `json:"name"`
	Order       int    `json:"order"`
	Auth        Auth   `json:"auth"`
	Description string `json:"description"`
}

// RequestDocument is a *.request.json file. Name is authoritative; the file name is only a label.
type RequestDocument struct {
	ID   ID     `json:"id"`
	Name string `json:"name"`
	// Order is the position among siblings (folders and requests), ascending. Ties sort by name, then id.
	Order       int         `json:"order"`
	Auth        Auth        `json:"auth"`
	HTTP        HTTPRequest `json:"http"`
	Description string      `json:"description"`
}

// HTTPRequest is a request as the user edits and saves it. Values are kept exactly as typed; encoding
// happens only when the request is prepared for sending.
type HTTPRequest struct {
	Method string `json:"method"`
	// URL is scheme, host and path. The query lives in Query, which is authoritative.
	URL     string     `json:"url"`
	Query   []KeyValue `json:"query"`
	Headers []KeyValue `json:"headers"`
	Body    Body       `json:"body"`
}

// NewHTTPRequest returns the defaults a request starts with.
func NewHTTPRequest() HTTPRequest {
	return HTTPRequest{Method: "GET", Query: []KeyValue{}, Headers: []KeyValue{}, Body: Body{Type: BodyNone}}
}

// Normalized returns the document with empty lists instead of nil ones, as it reads back from its file
// (and as the frontend expects: [] rather than null).
func (d RequestDocument) Normalized() RequestDocument {
	if d.HTTP.Query == nil {
		d.HTTP.Query = []KeyValue{}
	}
	if d.HTTP.Headers == nil {
		d.HTTP.Headers = []KeyValue{}
	}
	return d
}

func (d EnvironmentDocument) Normalized() EnvironmentDocument {
	if d.Variables == nil {
		d.Variables = []VariableBinding{}
	}
	return d
}

func (m CollectionManifest) Normalized() CollectionManifest {
	if m.Variables == nil {
		m.Variables = []VariableBinding{}
	}
	return m
}

// KeyValue is one editable row (query parameter or header). Order and duplicates are significant.
type KeyValue struct {
	Name    string `json:"name"`
	Value   string `json:"value"`
	Enabled bool   `json:"enabled"`
}

const (
	BodyNone = "none"
	// BodyText is text sent as UTF-8. ContentType is applied unless a Content-Type header is set.
	BodyText = "text"
)

// Body is a tagged union: Type is BodyNone or BodyText.
type Body struct {
	Type        string `json:"type"`
	Text        string `json:"text,omitempty"`
	ContentType string `json:"contentType,omitempty"`
}

const (
	AuthInherit = "inherit"
	AuthNone    = "none"
)

// Auth is the authentication of a request, folder or collection: AuthInherit or AuthNone.
type Auth struct {
	Type string `json:"type"`
}

// VariableBinding is one variable in a collection, environment or the global scope. A secret binding
// has no value in the file: the value lives in the credential store under the binding id.
type VariableBinding struct {
	ID          ID     `json:"id"`
	Name        string `json:"name"`
	Value       string `json:"value"`
	Secret      bool   `json:"secret"`
	Enabled     bool   `json:"enabled"`
	Description string `json:"description"`
}

// HasValidName reports whether the binding can be referenced as {{name}}.
func (b VariableBinding) HasValidName() bool { return template.IsValidName(b.Name) }

// EnvironmentDocument is environments/<name>.env.json: a named set of variables in a collection.
type EnvironmentDocument struct {
	ID    ID     `json:"id"`
	Name  string `json:"name"`
	Order int    `json:"order"`
	// ConfirmBeforeSending asks before sending with this environment selected (for example, production).
	ConfirmBeforeSending bool              `json:"confirmBeforeSending"`
	Variables            []VariableBinding `json:"variables"`
}

// IsSensitiveName reports whether a header, query parameter or variable name usually carries a
// credential. A name-based heuristic: it cannot recognize secrets in bodies or under arbitrary names.
func IsSensitiveName(name string) bool {
	name = strings.ToLower(name)
	switch name {
	case "authorization", "proxy-authorization", "cookie", "set-cookie":
		return true
	}
	for _, part := range []string{"token", "secret", "password", "passwd", "apikey", "api-key", "api_key", "session", "auth"} {
		if strings.Contains(name, part) {
			return true
		}
	}
	return false
}

// HoldsLiteralCredential reports whether a value in a credential-like row is a credential typed in
// literally. A value built from variables, such as "Bearer {{token}}", is not: around its references
// there is at most a scheme word.
func HoldsLiteralCredential(value string) bool {
	parts := template.Parse(value)
	hasReference := false
	var literal strings.Builder
	for _, p := range parts {
		if p.Kind == template.Text {
			literal.WriteString(p.Value)
		} else {
			hasReference = true
			literal.WriteByte(' ')
		}
	}
	if !hasReference {
		return value != ""
	}
	// Swift's .whitespaces: tab and the Unicode space separators, not line breaks.
	text := strings.TrimFunc(literal.String(), func(r rune) bool { return r == '\t' || unicode.Is(unicode.Zs, r) })
	if text == "" {
		return false
	}
	if utf8.RuneCountInString(text) > 12 {
		return true
	}
	for _, r := range text {
		if !unicode.IsLetter(r) {
			return true
		}
	}
	return false
}

// SensitiveFieldNames labels the rows (enabled or not) whose name looks sensitive and whose value is a
// literal credential, for example "Authorization (header)".
func (r HTTPRequest) SensitiveFieldNames() []string {
	var labels []string
	seen := map[string]bool{}
	add := func(rows []KeyValue, kind string) {
		for _, row := range rows {
			if !IsSensitiveName(row.Name) || !HoldsLiteralCredential(row.Value) {
				continue
			}
			label := row.Name + " (" + kind + ")"
			if !seen[label] {
				seen[label] = true
				labels = append(labels, label)
			}
		}
	}
	add(r.Headers, "header")
	add(r.Query, "query parameter")
	return labels
}

// RemovingSensitiveValues returns a copy with literal credentials in sensitive rows emptied; names,
// order and values built from variables are kept.
func (r HTTPRequest) RemovingSensitiveValues() HTTPRequest {
	strip := func(rows []KeyValue) []KeyValue {
		out := append([]KeyValue(nil), rows...)
		for i, row := range out {
			if IsSensitiveName(row.Name) && HoldsLiteralCredential(row.Value) {
				out[i].Value = ""
			}
		}
		return out
	}
	r.Headers = strip(r.Headers)
	r.Query = strip(r.Query)
	return r
}

// SensitiveNames lists the literal bindings that look like credentials and whose value is new or
// changed compared with previous (bindings matched by id). Values already in the file are not reported again.
func SensitiveNames(bindings, previous []VariableBinding) []string {
	old := map[ID]VariableBinding{}
	for _, b := range previous {
		if _, ok := old[b.ID]; !ok {
			old[b.ID] = b
		}
	}
	var names []string
	seen := map[string]bool{}
	for _, b := range bindings {
		if b.Secret || !HoldsLiteralCredential(b.Value) || !IsSensitiveName(b.Name) {
			continue
		}
		if prev, ok := old[b.ID]; ok && !prev.Secret && prev.Value == b.Value && prev.Name == b.Name {
			continue
		}
		if !seen[b.Name] {
			seen[b.Name] = true
			names = append(names, b.Name)
		}
	}
	return names
}
