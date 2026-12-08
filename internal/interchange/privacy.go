package interchange

import (
	"encoding/json"
	"maps"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/template"
)

// Recognizable credential syntax, independent of the field's name. A signal, not a guarantee: text saved
// without provenance can't be proven free of credentials.
var credentialSyntax = []*regexp.Regexp{
	regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----`),
	regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}`),
	regexp.MustCompile(`\b(?:AKIA|ASIA)[0-9A-Z]{16}\b`),
	regexp.MustCompile(`\bgh[pousr]_[A-Za-z0-9]{36,}\b`),
	regexp.MustCompile(`\bgithub_pat_[A-Za-z0-9_]{22,}`),
	regexp.MustCompile(`\bxox[abprs]-[A-Za-z0-9-]{10,}`),
	regexp.MustCompile(`\b[sr]k_(?:live|test)_[A-Za-z0-9]{16,}`),
	regexp.MustCompile(`\bAIza[0-9A-Za-z_-]{35}`),
	regexp.MustCompile(`\bsk-[A-Za-z0-9_-]{20,}`),
	regexp.MustCompile(`\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{16,}`),
}

func looksLikeCredential(text string) bool {
	return text != "" && slices.ContainsFunc(credentialSyntax, func(r *regexp.Regexp) bool { return r.MatchString(text) })
}

var machinePath = regexp.MustCompile(`(?:/Users/|/home/)[^/\s"'{}]+/|[A-Za-z]:\\Users\\`)

// containsMachinePath finds a path that names this computer's user, such as /Users/name/….
func containsMachinePath(text string) bool { return machinePath.MatchString(text) }

// authSchemes are HTTP authentication schemes (IANA registry plus common token schemes) that may precede
// a reference.
var authSchemes = map[string]bool{
	"basic": true, "bearer": true, "digest": true, "dpop": true, "hoba": true, "mutual": true, "negotiate": true,
	"ntlm": true, "oauth": true, "scram-sha-1": true, "scram-sha-256": true, "vapid": true, "token": true, "bot": true, "apikey": true,
}

// IsReferenceOnly reports a value that names its credential instead of containing it: {{token}} or
// Bearer {{token}}. It is stricter than the save-time check, which accepts short words around references.
func IsReferenceOnly(value string) bool {
	parts := template.Parse(value)
	switch len(parts) {
	case 1:
		return parts[0].Kind != template.Text
	case 2:
		scheme := parts[0].Value
		return parts[0].Kind == template.Text && parts[1].Kind != template.Text && strings.HasSuffix(scheme, " ") &&
			authSchemes[strings.ToLower(trimSpaces(scheme))]
	}
	return false
}

// trimSpaces trims spaces and tabs, not line breaks.
func trimSpaces(s string) string {
	return strings.TrimFunc(s, func(r rune) bool { return r == '\t' || unicode.Is(unicode.Zs, r) })
}

// classify says why a value in a field named name must not be shared as is; code is empty when it may.
func classify(name, value string) (code, reason string) {
	switch {
	case value == "":
	case looksLikeCredential(value):
		return "credential-detected", "It contains text that looks like a credential."
	case model.IsSensitiveName(name) && !IsReferenceOnly(value):
		return "credential-suspected", "Its name suggests a credential and its value is not just a variable reference."
	case containsMachinePath(value):
		return "machine-path", "It contains a path that names a user on this computer."
	}
	return "", ""
}

// content is the saved documents an export writes. It starts as the captured documents; the privacy
// review produces a redacted copy.
type content struct {
	manifest     model.CollectionManifest
	folders      map[model.ID]model.FolderManifest
	requests     map[model.ID]model.RequestDocument
	environments []model.EnvironmentDocument
}

func newContent(source *Source) content {
	c := content{manifest: source.Manifest, folders: map[model.ID]model.FolderManifest{}, requests: map[model.ID]model.RequestDocument{}}
	for _, f := range source.Folders {
		if _, ok := c.folders[f.ID()]; !ok {
			c.folders[f.ID()] = f.Manifest
		}
	}
	for _, r := range source.Requests {
		if _, ok := c.requests[r.ID()]; !ok {
			c.requests[r.ID()] = r.Document
		}
	}
	for _, e := range source.Environments {
		c.environments = append(c.environments, e.Document)
	}
	return c
}

// reviewPrivacy inspects every selected document, disabled rows included, and returns the findings plus
// the copy an "Export Redacted Copy" would write.
func reviewPrivacy(original content, source *Source) ([]Finding, content) {
	var findings []Finding
	redacted := content{manifest: original.manifest, folders: maps.Clone(original.folders), requests: maps.Clone(original.requests)}

	note := func(code string, entity Entity, field, message string) {
		findings = append(findings, Finding{Code: code, Severity: Security, Entity: entity, Field: field, Message: message,
			Remedy: "Export a redacted copy, or replace the value with a variable reference (a secret for credentials) and save."})
	}
	// A name that looks like a credential is replaced by a neutral one.
	reviewName := func(name *string, kind EntityKind, id model.ID) {
		if !looksLikeCredential(*name) {
			return
		}
		note("credential-in-name", newEntity(kind, id, *name), "name", "The name looks like it contains a credential. The redacted copy is named by its id.")
		*name = capitalized(string(kind)) + " " + id.String()[:8]
	}
	reviewBindings := func(bindings []model.VariableBinding, entity Entity, scope string) []model.VariableBinding {
		out := slices.Clone(bindings)
		for i, b := range bindings {
			if !b.Secret {
				if code, reason := classify(b.Name, b.Value); code != "" {
					note(code, entity, scope+" variable “"+b.Name+"”", reason+" The redacted copy keeps the variable with an empty value.")
					out[i].Value = ""
				}
			}
			if looksLikeCredential(b.Description) || containsMachinePath(b.Description) {
				note("credential-detected", entity, "description of "+scope+" variable “"+b.Name+"”",
					"The description contains text that looks like a credential or a private path. The redacted copy leaves it empty.")
				out[i].Description = ""
			}
		}
		return out
	}
	// Descriptions are free text: only recognizable credentials and private paths are flagged.
	reviewDescription := func(text *string, entity Entity) {
		if !looksLikeCredential(*text) && !containsMachinePath(*text) {
			return
		}
		note("credential-detected", entity, "description", "The description contains text that looks like a credential or a private path. The redacted copy leaves it empty.")
		*text = ""
	}

	if source.Scope.includesCollectionContent() {
		collection := source.collectionEntity()
		reviewName(&redacted.manifest.Name, KindCollection, redacted.manifest.ID)
		reviewDescription(&redacted.manifest.Description, collection)
		redacted.manifest.Variables = reviewBindings(original.manifest.Variables, collection, "collection")
		ids := slices.Collect(maps.Keys(original.folders))
		slices.SortFunc(ids, func(a, b model.ID) int { return strings.Compare(a.String(), b.String()) })
		for _, id := range ids {
			folder := original.folders[id]
			entity := newEntity(KindFolder, id, folder.Name)
			reviewName(&folder.Name, KindFolder, id)
			reviewDescription(&folder.Description, entity)
			redacted.folders[id] = folder
		}
	}
	for _, environment := range original.environments {
		entity := newEntity(KindEnvironment, environment.ID, environment.Name)
		reviewName(&environment.Name, KindEnvironment, environment.ID)
		environment.Variables = reviewBindings(environment.Variables, entity, "environment")
		redacted.environments = append(redacted.environments, environment)
	}
	for _, entry := range source.Requests {
		document, ok := original.requests[entry.ID()]
		if !ok {
			continue
		}
		entity := newEntity(KindRequest, document.ID, document.Name)
		reviewName(&document.Name, KindRequest, document.ID)
		reviewDescription(&document.Description, entity)
		document.HTTP = reviewRequest(document.HTTP, entity, note)
		redacted.requests[entry.ID()] = document
	}
	return findings, redacted
}

type noteFunc func(code string, entity Entity, field, message string)

func reviewRequest(http model.HTTPRequest, entity Entity, note noteFunc) model.HTTPRequest {
	const keep = " The redacted copy keeps the row with an empty value."
	rows := func(rows []model.KeyValue, kind string) []model.KeyValue {
		out := slices.Clone(rows)
		for i, row := range rows {
			if code, reason := classify(row.Name, row.Value); code != "" {
				note(code, entity, kind+" "+strconv.Itoa(i+1)+" “"+row.Name+"”", reason+keep)
				out[i].Value = ""
			}
		}
		return out
	}
	http.Headers = rows(http.Headers, "header")
	http.Query = rows(http.Query, "query parameter")
	http.URL = reviewURL(http.URL, entity, note)

	if http.Body.Type == model.BodyText && http.Body.Text != "" {
		fields := bodyCredentialFields(http.Body.Text, http.Body.ContentType)
		for _, f := range fields {
			note(f.code, entity, f.label, f.reason+" Tavo can't remove it without rewriting the body, so the redacted copy leaves the whole body empty.")
		}
		if len(fields) > 0 {
			http.Body.Text = ""
		}
	}
	return http
}

// unescapedOr percent-decodes text, keeping it as written when the escapes are invalid.
func unescapedOr(text string) string {
	if decoded, err := url.PathUnescape(text); err == nil {
		return decoded
	}
	return text
}

// userInfo returns the byte range of "user:password@" in the URL's authority, if any.
func userInfo(text string) (start, end int, ok bool) {
	scheme := strings.Index(text, "://")
	if scheme < 0 {
		return 0, 0, false
	}
	start = scheme + 3
	authority := text[start:]
	if i := strings.IndexAny(authority, "/?#"); i >= 0 {
		authority = authority[:i]
	}
	at := strings.LastIndexByte(authority, '@')
	if at < 0 {
		return 0, 0, false
	}
	return start, start + at + 1, true
}

// reviewURL covers user information and credential-like query pairs written into the URL itself.
func reviewURL(text string, entity Entity, note noteFunc) string {
	if start, end, ok := userInfo(text); ok {
		note("credential-in-url", entity, "URL user information", "The URL contains a user name or password. The redacted copy removes them from the URL.")
		text = text[:start] + text[end:]
	}
	// Credential-shaped text before the query: the redacted copy leaves that part empty, since no
	// surgical edit can be shown to keep the rest of the URL meaningful.
	redactPatterns := func(part string) string {
		if !looksLikeCredential(part) && !containsMachinePath(part) {
			return part
		}
		note("credential-detected", entity, "URL", "The URL contains text that looks like a credential. The redacted copy leaves the URL empty.")
		return ""
	}
	base, rest, hasQuery := strings.Cut(text, "?")
	if !hasQuery {
		return redactPatterns(text)
	}
	query, fragment := rest, ""
	if i := strings.IndexByte(rest, '#'); i >= 0 {
		query, fragment = rest[:i], rest[i:]
	}
	pairs := strings.Split(query, "&")
	for i, pair := range pairs {
		name, value, _ := strings.Cut(pair, "=")
		decoded := unescapedOr(name)
		if code, reason := classify(decoded, unescapedOr(value)); code != "" {
			note(code, entity, "URL query “"+decoded+"”", reason+" The redacted copy keeps the parameter with an empty value.")
			pairs[i] = name + "="
		}
	}
	return redactPatterns(base) + "?" + strings.Join(pairs, "&") + fragment
}

type bodyField struct{ code, label, reason string }

var (
	jsonMember = regexp.MustCompile(`"((?:[^"\\]|\\.){1,200})"\s*:\s*(?:"((?:[^"\\]|\\.)*)"|([^\s,}\]"{\[][^,}\]\n]*))`)
	// The closing name is compared in code: RE2 has no back-references.
	xmlElement = regexp.MustCompile(`<([A-Za-z_][\w.-]{0,100})(?:\s[^>]*)?>([^<]+)</([A-Za-z_][\w.-]*)>`)
)

// bodyCredentialFields finds credential-like fields in a text body without parsing or reserializing it,
// so a body without findings is written byte for byte.
func bodyCredentialFields(text, contentType string) []bodyField {
	var fields []bodyField
	seen := map[string]bool{}
	add := func(code, label, reason string) {
		if !seen[label] {
			seen[label] = true
			fields = append(fields, bodyField{code, label, reason})
		}
	}
	if looksLikeCredential(text) {
		add("credential-detected", "body", "The body contains text that looks like a credential.")
	}
	if containsMachinePath(text) {
		add("machine-path", "body", "The body contains a path that names a user on this computer.")
	}
	suspicious := func(name, value string) bool {
		return model.IsSensitiveName(name) && value != "" && !IsReferenceOnly(value)
	}
	// JSON-like members, including JSON that is only valid after substitution ("n": {{count}}).
	for _, m := range jsonMember.FindAllStringSubmatchIndex(text, -1) {
		key := text[m[2]:m[3]]
		var value string
		if m[4] >= 0 {
			value = unescapeJSON(text[m[4]:m[5]])
		} else {
			value = text[m[6]:m[7]]
		}
		if suspicious(key, value) {
			add("credential-suspected", "body field “"+key+"”", "The body has a field whose name suggests a credential.")
		}
	}
	// XML-like elements: <password>…</password>.
	for _, m := range xmlElement.FindAllStringSubmatch(text, -1) {
		if m[1] == m[3] && suspicious(m[1], m[2]) {
			add("credential-suspected", "body element “"+m[1]+"”", "The body has an element whose name suggests a credential.")
		}
	}
	// Form-encoded text: name=value&name=value.
	isForm := strings.Contains(strings.ToLower(contentType), "x-www-form-urlencoded") ||
		!strings.ContainsFunc(text, unicode.IsSpace) && strings.Contains(text, "=") && !strings.HasPrefix(text, "{") && !strings.HasPrefix(text, "<")
	if isForm {
		for pair := range strings.SplitSeq(text, "&") {
			name, value, _ := strings.Cut(pair, "=")
			if name = unescapedOr(name); suspicious(name, unescapedOr(value)) {
				add("credential-suspected", "body field “"+name+"”", "The body has a form field whose name suggests a credential.")
			}
		}
	}
	return fields
}

func unescapeJSON(text string) string {
	var out string
	if json.Unmarshal([]byte(`"`+text+`"`), &out) == nil {
		return out
	}
	return text
}
