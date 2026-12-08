package interchange

import (
	"encoding/base64"
	"slices"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/template"
)

// builder turns a reader's draft into Tavo documents, shared by every format so behavior that Tavo's
// model can't hold is converted or reported the same way:
//   - authentication with a fixed wire form (bearer, basic with literal values, API key) becomes a header
//     or query row on each request that uses it, inherited or not; other kinds are reported;
//   - collection and folder headers are copied into the requests below them (a request's own header wins);
//   - recognized credentials become secret variables, or are kept as written when the user chooses so;
//   - siblings get Tavo's order steps in the source order.
type builder struct {
	options    ImportOptions
	report     *report
	collection Entity
	taken      map[string]bool

	createdSecrets []model.VariableBinding
	// secretsByValue keeps one secret per distinct field name and value, so a token copied into many
	// requests is one variable.
	secretsByValue  map[string]string
	secretValues    map[model.ID]string
	hasCredentials  bool
	declaredSecrets map[model.ID]bool
}

type inheritedAuth struct {
	auth   importedAuth
	origin string
}

const ownRequest = "the request"

func finishImport(d *draft, format ImportFormat, options ImportOptions, r *report) *ImportPlan {
	b := &builder{options: options, report: r, taken: map[string]bool{}, secretsByValue: map[string]string{},
		secretValues: map[model.ID]string{}, declaredSecrets: d.declaredSecrets}
	for _, name := range options.TakenVariableNames {
		b.taken[name] = true
	}
	for _, v := range d.variables {
		b.taken[v.Name] = true
	}
	for _, e := range d.environments {
		for _, v := range e.Variables {
			b.taken[v.Name] = true
		}
	}
	id := model.NewID()
	if d.collectionID != nil {
		id = *d.collectionID
	}
	b.collection = newEntity(KindCollection, id, d.name)

	auth := inheritedAuth{d.auth, "the collection"}
	if auth.auth.kind == authInherit {
		auth.auth.kind = authNone
	}
	var headers []originHeader
	for _, h := range d.headers {
		headers = append(headers, originHeader{h, "the collection"})
	}
	if len(d.headers) > 0 {
		r.add("inherited-headers", Lossy, b.collection, "headers",
			"Tavo has no collection headers, so they were added to every request (a request's own header with the same name wins).")
	}
	nodes := b.nodes(d.items, auth, headers)

	name := d.name
	if name == "" {
		name = "Imported Collection"
	}
	manifest := model.CollectionManifest{ID: id, Name: name, Auth: model.Auth{Type: model.AuthNone}, Description: d.description}
	manifest.Variables = b.reviewBindings(d.variables, b.collection, "collection")
	environments := slices.Clone(d.environments)
	for i := range environments {
		e := &environments[i]
		e.Order = (i + 1) * storage.OrderStep
		if e.Name == "" {
			e.Name = "Environment " + strconv.Itoa(i+1)
		}
		e.Variables = b.reviewBindings(e.Variables, newEntity(KindEnvironment, e.ID, e.Name), "environment")
	}
	manifest.Variables = append(manifest.Variables, b.createdSecrets...)
	if b.mustEmptyDescription(manifest.Description, b.collection) {
		manifest.Description = ""
	}
	return &ImportPlan{
		Format: format, FormatTitle: d.formatTitle,
		Content:  ImportedCollection{Manifest: manifest, Nodes: nodes, Environments: environments},
		Findings: ordered(r.findings), HasCredentials: b.hasCredentials, SecretValues: b.secretValues,
	}
}

type originHeader struct {
	row    model.KeyValue
	origin string
}

func (b *builder) nodes(items []draftNode, auth inheritedAuth, headers []originHeader) []storage.Item {
	out := []storage.Item{}
	for i, item := range items {
		order := (i + 1) * storage.OrderStep
		if item.request != nil {
			document := b.document(item.request, order, auth, headers)
			out = append(out, storage.Item{Request: &document})
			continue
		}
		folder := item.folder
		entity := newEntity(KindFolder, folder.id, folder.name)
		if len(folder.headers) > 0 {
			b.report.add("inherited-headers", Lossy, entity, "headers",
				"Tavo has no folder headers, so they were added to each request in the folder (a request's own header with the same name wins).")
		}
		label := "folder “" + folder.name + "”"
		effective := auth
		if folder.auth.kind != authInherit {
			effective = inheritedAuth{folder.auth, label}
		}
		below := slices.Clone(headers)
		for _, h := range folder.headers {
			below = append(below, originHeader{h, label})
		}
		children := b.nodes(folder.items, effective, below)
		name := folder.name
		if name == "" {
			name = "Untitled Folder"
		}
		manifest := model.FolderManifest{ID: folder.id, Name: name, Order: order, Auth: modelAuth(folder.auth), Description: folder.description}
		if b.mustEmptyDescription(manifest.Description, entity) {
			manifest.Description = ""
		}
		out = append(out, storage.Item{Folder: &manifest, Children: children})
	}
	return out
}

// modelAuth keeps the only choice Tavo stores: none, or inherit.
func modelAuth(auth importedAuth) model.Auth {
	if auth.kind == authNone {
		return model.Auth{Type: model.AuthNone}
	}
	return model.Auth{Type: model.AuthInherit}
}

func (b *builder) document(request *draftRequest, order int, auth inheritedAuth, headers []originHeader) model.RequestDocument {
	name := request.name
	if name == "" {
		name = "Untitled Request"
	}
	entity := newEntity(KindRequest, request.id, name)
	http := request.http
	// Inherited headers come first, as collection and folder headers do in Bruno and Insomnia.
	own := map[string]bool{}
	for _, h := range http.Headers {
		if h.Enabled {
			own[strings.ToLower(h.Name)] = true
		}
	}
	merged := []model.KeyValue{}
	for _, h := range headers {
		if !own[strings.ToLower(h.row.Name)] {
			merged = append(merged, h.row)
		}
	}
	http.Headers = append(merged, http.Headers...)
	http.Query = slices.Clone(http.Query)

	effective := auth
	if request.auth.kind != authInherit {
		effective = inheritedAuth{request.auth, ownRequest}
	}
	b.apply(effective, &http, entity)
	document := model.RequestDocument{ID: request.id, Name: name, Order: order, Auth: modelAuth(request.auth), HTTP: http, Description: request.description}.Normalized()
	document.HTTP = b.reviewRequest(document.HTTP, entity)
	if b.mustEmptyDescription(document.Description, entity) {
		document.Description = ""
	}
	return document
}

func (b *builder) apply(effective inheritedAuth, http *model.HTTPRequest, entity Entity) {
	auth, origin := effective.auth, effective.origin
	inherited := origin != ownRequest
	severity, from := Info, ""
	if inherited {
		severity = Lossy
		from = " It is inherited from " + origin + "; Tavo has no inherited authentication yet, so a later change there won't reach this request."
	}
	add := func(header model.KeyValue, inQuery bool, kind string) {
		rows, where := &http.Headers, "header"
		if inQuery {
			rows, where = &http.Query, "query parameter"
		}
		if slices.ContainsFunc(*rows, func(r model.KeyValue) bool { return r.Enabled && strings.EqualFold(r.Name, header.Name) }) {
			b.report.add("auth-shadowed", Info, entity, "authentication",
				kind+" authentication was not added because the request already sets “"+header.Name+"”.")
			return
		}
		*rows = append(*rows, header)
		b.report.add("auth-converted", severity, entity, "authentication",
			kind+" authentication became the "+where+" “"+header.Name+"”."+from)
	}
	switch auth.kind {
	case authBearer:
		value := auth.first
		if auth.second != "" {
			value = auth.second + " " + auth.first
		}
		add(row("Authorization", value), false, "Bearer")
	case authBasic:
		if template.ContainsSyntax(auth.first + auth.second) {
			b.report.add("auth-unsupported", Lossy, entity, "authentication",
				"Basic authentication built from variables can't be converted: Tavo has no Basic authentication yet. The request is imported without it.",
				"Add an Authorization header with the encoded credentials.")
			return
		}
		add(row("Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte(auth.first+":"+auth.second))), false, "Basic")
	case authAPIKey:
		if auth.first != "" {
			add(row(auth.first, auth.second), auth.inQuery, "API key")
		}
	case authUnsupported:
		message := auth.first + " authentication is not supported yet; the request is imported without it."
		if inherited {
			message += " It is inherited from " + origin + "."
		}
		b.report.add("auth-unsupported", Lossy, entity, "authentication", message,
			"Add the credentials as headers or wait for Tavo's authentication support.")
	}
}

// Credentials

func isCredential(name, value string) bool {
	if value == "" || IsReferenceOnly(value) {
		return false
	}
	return model.IsSensitiveName(name) && model.HoldsLiteralCredential(value) || looksLikeCredential(value)
}

// secretReference is the variable name for a credential, creating its secret variable the first time.
func (b *builder) secretReference(fieldName, value string) string {
	key := strings.ToLower(fieldName) + "\x00" + value
	if name, ok := b.secretsByValue[key]; ok {
		return name
	}
	name := variableName(fieldName, b.taken)
	b.taken[name] = true
	secret := model.VariableBinding{ID: model.NewID(), Name: name, Secret: true, Enabled: true, Description: "Imported credential"}
	b.createdSecrets = append(b.createdSecrets, secret)
	b.secretValues[secret.ID] = value
	b.secretsByValue[key] = name
	return name
}

// variableName is a valid, unused variable name derived from a header, parameter or other label.
func variableName(fieldName string, taken map[string]bool) string {
	name := strings.Map(func(r rune) rune {
		if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || strings.ContainsRune("_.-", r) {
			return r
		}
		return '_'
	}, strings.ToLower(fieldName))
	if !template.IsValidName(name) {
		name = "_" + name
	}
	candidate := name
	for suffix := 2; taken[candidate]; suffix++ {
		candidate = name + "_" + strconv.Itoa(suffix)
	}
	return candidate
}

// authScheme splits "Bearer abc" so the scheme stays visible around the reference.
func authScheme(value string) (scheme, rest string, ok bool) {
	scheme, rest, ok = strings.Cut(strings.TrimLeft(value, " "), " ")
	rest = strings.TrimLeft(rest, " ")
	if !ok || rest == "" || utf8.RuneCountInString(scheme) > 12 || strings.ContainsFunc(scheme, func(r rune) bool { return !unicode.IsLetter(r) }) {
		return "", value, false
	}
	return scheme, rest, true
}

func (b *builder) reviewRequest(http model.HTTPRequest, entity Entity) model.HTTPRequest {
	secrets := b.options.Credentials == CredentialsAsSecrets
	rows := func(rows []model.KeyValue, kind string) []model.KeyValue {
		out := slices.Clone(rows)
		for i, header := range rows {
			if !isCredential(header.Name, header.Value) {
				continue
			}
			b.hasCredentials = true
			fieldName := kind + " “" + header.Name + "”"
			if !secrets {
				b.report.add("credential-plain-text", Security, entity, fieldName, "A value that looks like a credential is kept in the collection files.")
				continue
			}
			scheme, value, ok := authScheme(header.Value)
			if ok {
				scheme += " "
			}
			name := b.secretReference(header.Name, value)
			out[i].Value = scheme + "{{" + name + "}}"
			b.report.add("credential-secret", Security, entity, fieldName,
				"A value that looks like a credential is now the secret variable “"+name+"”, stored in the system keychain.")
		}
		return out
	}
	http.Headers = rows(http.Headers, "header")
	http.Query = rows(http.Query, "query parameter")

	if start, end, ok := userInfo(http.URL); ok && !IsReferenceOnly(http.URL[start:end-1]) {
		b.hasCredentials = true
		if secrets {
			http.URL = http.URL[:start] + http.URL[end:]
			b.report.add("credential-removed", Security, entity, "URL user information",
				"The URL contained a user name or password, which was removed.", "Add the credentials as a secret variable in an Authorization header.")
		} else {
			b.report.add("credential-plain-text", Security, entity, "URL user information", "The URL keeps a user name or password in the collection files.")
		}
	}
	if looksLikeCredential(http.URL) {
		b.hasCredentials = true
		if secrets {
			http.URL = ""
			b.report.add("credential-removed", Security, entity, "URL",
				"The URL contains text that looks like a credential and Tavo can't remove just that part, so the URL was left empty.",
				"Enter the URL again with a secret variable in place of the credential.")
		} else {
			b.report.add("credential-plain-text", Security, entity, "URL", "The URL keeps text that looks like a credential in the collection files.")
		}
	}
	if http.Body.Type == model.BodyText && http.Body.Text != "" {
		fields := bodyCredentialFields(http.Body.Text, http.Body.ContentType)
		if len(fields) > 0 {
			b.hasCredentials = true
			if secrets {
				http.Body.Text = ""
			}
		}
		for _, f := range fields {
			if secrets {
				b.report.add("credential-removed", Security, entity, f.label,
					f.reason+" Tavo can't move part of a body into a secret, so the body was left empty.",
					"Import with credentials kept in plain text and replace them with secret variables, or enter the body again.")
			} else {
				b.report.add("credential-plain-text", Security, entity, f.label, f.reason+" It is kept in the collection files.")
			}
		}
	}
	return http
}

func (b *builder) reviewBindings(bindings []model.VariableBinding, entity Entity, scope string) []model.VariableBinding {
	out := append([]model.VariableBinding{}, bindings...)
	for i, v := range out {
		if v.Secret {
			continue
		}
		declared := b.declaredSecrets[v.ID]
		if !declared && !isCredential(v.Name, v.Value) {
			continue
		}
		if v.Value == "" {
			out[i].Secret = true
			continue
		}
		b.hasCredentials = true
		fieldName := scope + " variable “" + v.Name + "”"
		why, kept := "Its value looks like a credential", "Its value looks like a credential and"
		if declared {
			why, kept = "The source marks it secret", "The source marks it secret, but"
		}
		if b.options.Credentials == CredentialsAsSecrets {
			out[i].Secret, out[i].Value = true, ""
			b.secretValues[v.ID] = v.Value
			b.report.add("credential-secret", Security, entity, fieldName, why+"; it is now a secret, stored in the system keychain.")
		} else {
			b.report.add("credential-plain-text", Security, entity, fieldName, kept+" it is kept in the collection files.")
		}
	}
	return out
}

// mustEmptyDescription reports a description holding something that looks like a credential, and whether
// it has to be left out.
func (b *builder) mustEmptyDescription(text string, entity Entity) bool {
	if !looksLikeCredential(text) {
		return false
	}
	b.hasCredentials = true
	if b.options.Credentials == CredentialsAsSecrets {
		b.report.add("credential-removed", Security, entity, "description", "The description contains text that looks like a credential, so it was left out.")
		return true
	}
	b.report.add("credential-plain-text", Security, entity, "description", "The description keeps text that looks like a credential.")
	return false
}
