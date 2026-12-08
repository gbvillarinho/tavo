package model

import (
	"encoding/json"
	"fmt"
	"strconv"

	"github.com/gbvillarinho/tavo/internal/jsonfile"
)

// InvalidFileError means a file could not be read as the document it should be.
type InvalidFileError struct{ Reason string }

func (e *InvalidFileError) Error() string { return e.Reason }

// NewerSchemaError means a file uses a schema version this build does not know. It is never rewritten.
type NewerSchemaError struct{ Version int }

func (e *NewerSchemaError) Error() string {
	return fmt.Sprintf("uses schema version %d, which needs a newer version of Tavo", e.Version)
}

// The canonical bytes of each document.

func MarshalCollection(m CollectionManifest) ([]byte, error) {
	return jsonfile.Marshal(CollectionObject(m))
}
func MarshalFolder(m FolderManifest) ([]byte, error)   { return jsonfile.Marshal(FolderObject(m)) }
func MarshalRequest(d RequestDocument) ([]byte, error) { return jsonfile.Marshal(RequestObject(d)) }
func MarshalEnvironment(d EnvironmentDocument) ([]byte, error) {
	return jsonfile.Marshal(EnvironmentObject(d))
}

// CollectionObject is collection.json as a JSON object.
func CollectionObject(m CollectionManifest) jsonfile.Object {
	o := jsonfile.Object{
		"schemaVersion": SupportedSchemaVersion,
		"id":            m.ID,
		"name":          m.Name,
		"auth":          authObject(m.Auth),
		"variables":     BindingObjects(m.Variables),
	}
	// Optional so files without a description keep their bytes.
	if m.Description != "" {
		o["description"] = m.Description
	}
	return o
}

func FolderObject(m FolderManifest) jsonfile.Object {
	o := jsonfile.Object{
		"schemaVersion": SupportedSchemaVersion,
		"id":            m.ID,
		"name":          m.Name,
		"order":         m.Order,
		"auth":          authObject(m.Auth),
	}
	if m.Description != "" {
		o["description"] = m.Description
	}
	return o
}

func RequestObject(d RequestDocument) jsonfile.Object {
	o := jsonfile.Object{
		"schemaVersion": SupportedSchemaVersion,
		"id":            d.ID,
		"name":          d.Name,
		"order":         d.Order,
		"protocol":      "http",
		"auth":          authObject(d.Auth),
		"http":          httpObject(d.HTTP),
	}
	if d.Description != "" {
		o["description"] = d.Description
	}
	return o
}

func EnvironmentObject(d EnvironmentDocument) jsonfile.Object {
	return jsonfile.Object{
		"schemaVersion":        SupportedSchemaVersion,
		"id":                   d.ID,
		"name":                 d.Name,
		"order":                d.Order,
		"confirmBeforeSending": d.ConfirmBeforeSending,
		"variables":            BindingObjects(d.Variables),
	}
}

func authObject(a Auth) jsonfile.Object {
	if a.Type == AuthInherit {
		return jsonfile.Object{"type": AuthInherit}
	}
	return jsonfile.Object{"type": AuthNone}
}

func httpObject(r HTTPRequest) jsonfile.Object {
	body := jsonfile.Object{"type": BodyNone}
	if r.Body.Type == BodyText {
		body = jsonfile.Object{"type": BodyText, "text": r.Body.Text, "contentType": r.Body.ContentType}
	}
	return jsonfile.Object{
		"method":  r.Method,
		"url":     r.URL,
		"query":   rowObjects(r.Query),
		"headers": rowObjects(r.Headers),
		"body":    body,
	}
}

func rowObjects(rows []KeyValue) []any {
	out := make([]any, len(rows))
	for i, row := range rows {
		out[i] = jsonfile.Object{"name": row.Name, "value": row.Value, "enabled": row.Enabled}
	}
	return out
}

// BindingObjects writes every key, so a file that sets one explicitly round-trips; a secret binding
// carries no "value" key.
func BindingObjects(bindings []VariableBinding) []any {
	out := make([]any, len(bindings))
	for i, b := range bindings {
		o := jsonfile.Object{"id": b.ID, "name": b.Name, "enabled": b.Enabled, "description": b.Description, "secret": b.Secret}
		if !b.Secret {
			o["value"] = b.Value
		}
		out[i] = o
	}
	return out
}

// Reading. Each Read function returns the document and the key paths it does not understand: such a
// file loads read-only, because saving it would drop them.

func ReadCollection(data []byte) (CollectionManifest, []string, error) {
	return readFile(data, decodeCollection, CollectionObject)
}

func ReadFolder(data []byte) (FolderManifest, []string, error) {
	return readFile(data, decodeFolder, FolderObject)
}

func ReadRequest(data []byte) (RequestDocument, []string, error) {
	return readFile(data, decodeRequest, RequestObject)
}

func ReadEnvironment(data []byte) (EnvironmentDocument, []string, error) {
	return readFile(data, decodeEnvironment, EnvironmentObject)
}

func readFile[T any](data []byte, decode func(reader) (T, error), encode func(T) jsonfile.Object) (T, []string, error) {
	var zero T
	parsed, err := jsonfile.Parse(data)
	if err != nil {
		return zero, nil, &InvalidFileError{"Not valid JSON: " + err.Error()}
	}
	obj, ok := parsed.(jsonfile.Object)
	if !ok {
		return zero, nil, &InvalidFileError{"Expected a JSON object at the top level."}
	}
	version, ok := wholeNumber(obj["schemaVersion"])
	if !ok || version < 1 {
		return zero, nil, &InvalidFileError{"Missing or invalid “schemaVersion”."}
	}
	if version > SupportedSchemaVersion {
		return zero, nil, &NewerSchemaError{int(version)}
	}
	value, err := decode(reader{obj: obj})
	if err != nil {
		return zero, nil, err
	}
	known, err := jsonfile.Parse(mustMarshal(encode(value)))
	if err != nil {
		return zero, nil, &InvalidFileError{"Could not re-encode the file for verification."}
	}
	return value, jsonfile.UnknownKeyPaths(obj, known), nil
}

func mustMarshal(o jsonfile.Object) []byte {
	data, err := jsonfile.Marshal(o)
	if err != nil {
		panic(err) // Objects built by this package only hold supported types.
	}
	return data
}

func wholeNumber(v any) (int64, bool) {
	n, ok := v.(json.Number)
	if !ok {
		return 0, false
	}
	i, err := n.Int64()
	return i, err == nil
}

func decodeCollection(r reader) (CollectionManifest, error) {
	m := CollectionManifest{Auth: Auth{AuthNone}}
	var err error
	if m.ID, err = r.id("id"); err != nil {
		return m, err
	}
	if m.Name, err = r.str("name", ""); err != nil {
		return m, err
	}
	if m.Auth, err = r.auth("auth", AuthNone); err != nil {
		return m, err
	}
	if m.Variables, err = r.bindings("variables"); err != nil {
		return m, err
	}
	m.Description, err = r.str("description", "")
	return m, err
}

func decodeFolder(r reader) (FolderManifest, error) {
	var m FolderManifest
	var err error
	if m.ID, err = r.id("id"); err != nil {
		return m, err
	}
	if m.Name, err = r.str("name", ""); err != nil {
		return m, err
	}
	if m.Order, err = r.integer("order", 0); err != nil {
		return m, err
	}
	if m.Auth, err = r.auth("auth", AuthInherit); err != nil {
		return m, err
	}
	m.Description, err = r.str("description", "")
	return m, err
}

func decodeRequest(r reader) (RequestDocument, error) {
	var d RequestDocument
	kind, present := r.obj["protocol"].(string)
	if !present {
		if _, exists := r.obj["protocol"]; exists {
			return d, r.mismatch("protocol")
		}
		return d, r.missing("protocol")
	}
	if kind != "http" {
		return d, r.corrupted("protocol", "Protocol “"+kind+"” is not supported by this version of Tavo.")
	}
	var err error
	if d.ID, err = r.id("id"); err != nil {
		return d, err
	}
	if d.Name, err = r.str("name", ""); err != nil {
		return d, err
	}
	if d.Order, err = r.integer("order", 0); err != nil {
		return d, err
	}
	if d.Auth, err = r.auth("auth", AuthInherit); err != nil {
		return d, err
	}
	d.HTTP = NewHTTPRequest()
	if sub, ok, err := r.object("http"); err != nil {
		return d, err
	} else if ok {
		if d.HTTP, err = decodeHTTP(sub); err != nil {
			return d, err
		}
	}
	d.Description, err = r.str("description", "")
	return d, err
}

func decodeHTTP(r reader) (HTTPRequest, error) {
	h := NewHTTPRequest()
	var err error
	if h.Method, err = r.str("method", "GET"); err != nil {
		return h, err
	}
	if h.URL, err = r.str("url", ""); err != nil {
		return h, err
	}
	if h.Query, err = r.rows("query"); err != nil {
		return h, err
	}
	if h.Headers, err = r.rows("headers"); err != nil {
		return h, err
	}
	sub, ok, err := r.object("body")
	if err != nil || !ok {
		return h, err
	}
	kind, err := sub.requiredString("type")
	if err != nil {
		return h, err
	}
	switch kind {
	case BodyNone:
	case BodyText:
		h.Body.Type = BodyText
		if h.Body.Text, err = sub.str("text", ""); err != nil {
			return h, err
		}
		if h.Body.ContentType, err = sub.str("contentType", ""); err != nil {
			return h, err
		}
	default:
		return h, sub.corrupted("type", "Body type “"+kind+"” is not supported by this version of Tavo.")
	}
	return h, nil
}

func decodeEnvironment(r reader) (EnvironmentDocument, error) {
	var d EnvironmentDocument
	var err error
	if d.ID, err = r.id("id"); err != nil {
		return d, err
	}
	if d.Name, err = r.str("name", ""); err != nil {
		return d, err
	}
	if d.Order, err = r.integer("order", 0); err != nil {
		return d, err
	}
	if d.ConfirmBeforeSending, err = r.boolean("confirmBeforeSending", false); err != nil {
		return d, err
	}
	d.Variables, err = r.bindings("variables")
	return d, err
}

// reader reads fields of one JSON object, applying the same defaults and producing the same kind of
// messages as the Swift decoders did.
type reader struct {
	obj  jsonfile.Object
	path []string
}

func (r reader) at(key string) []string { return append(append([]string(nil), r.path...), key) }

func (r reader) missing(key string) error {
	return &InvalidFileError{"Missing “" + key + "”" + jsonfile.Location(r.path)}
}

func (r reader) mismatch(key string) error {
	return &InvalidFileError{"Unexpected value" + jsonfile.Location(r.at(key))}
}

func (r reader) corrupted(key, message string) error {
	return &InvalidFileError{message + jsonfile.Location(r.at(key))}
}

// value returns the key's value; absent and null both count as absent.
func (r reader) value(key string) (any, bool) {
	v, ok := r.obj[key]
	return v, ok && v != nil
}

func (r reader) str(key, def string) (string, error) {
	v, ok := r.value(key)
	if !ok {
		return def, nil
	}
	s, ok := v.(string)
	if !ok {
		return "", r.mismatch(key)
	}
	return s, nil
}

func (r reader) requiredString(key string) (string, error) {
	if _, ok := r.value(key); !ok {
		return "", r.missing(key)
	}
	return r.str(key, "")
}

func (r reader) boolean(key string, def bool) (bool, error) {
	v, ok := r.value(key)
	if !ok {
		return def, nil
	}
	b, ok := v.(bool)
	if !ok {
		return false, r.mismatch(key)
	}
	return b, nil
}

func (r reader) integer(key string, def int) (int, error) {
	v, ok := r.value(key)
	if !ok {
		return def, nil
	}
	n, ok := wholeNumber(v)
	if !ok || int64(int(n)) != n {
		return 0, r.mismatch(key)
	}
	return int(n), nil
}

func (r reader) id(key string) (ID, error) {
	if _, ok := r.value(key); !ok {
		return ID{}, r.missing(key)
	}
	s, err := r.str(key, "")
	if err != nil {
		return ID{}, err
	}
	id, err := ParseID(s)
	if err != nil {
		return ID{}, r.corrupted(key, "Attempted to decode UUID from invalid UUID string.")
	}
	return id, nil
}

func (r reader) object(key string) (reader, bool, error) {
	v, ok := r.value(key)
	if !ok {
		return reader{}, false, nil
	}
	o, ok := v.(jsonfile.Object)
	if !ok {
		return reader{}, false, r.mismatch(key)
	}
	return reader{obj: o, path: r.at(key)}, true, nil
}

// objects returns the elements of an array of objects, each with its path.
func (r reader) objects(key string) ([]reader, error) {
	v, ok := r.value(key)
	if !ok {
		return nil, nil
	}
	items, ok := v.([]any)
	if !ok {
		return nil, r.mismatch(key)
	}
	out := make([]reader, len(items))
	for i, item := range items {
		o, ok := item.(jsonfile.Object)
		element := append(r.at(key), "["+strconv.Itoa(i)+"]")
		if !ok {
			return nil, &InvalidFileError{"Unexpected value" + jsonfile.Location(element)}
		}
		out[i] = reader{obj: o, path: element}
	}
	return out, nil
}

func (r reader) auth(key, def string) (Auth, error) {
	sub, ok, err := r.object(key)
	if err != nil || !ok {
		return Auth{def}, err
	}
	kind, err := sub.requiredString("type")
	if err != nil {
		return Auth{}, err
	}
	if kind != AuthInherit && kind != AuthNone {
		return Auth{}, sub.corrupted("type", "Authentication type “"+kind+"” is not supported by this version of Tavo.")
	}
	return Auth{kind}, nil
}

func (r reader) rows(key string) ([]KeyValue, error) {
	elements, err := r.objects(key)
	if err != nil {
		return nil, err
	}
	rows := make([]KeyValue, 0, len(elements))
	for _, e := range elements {
		var row KeyValue
		if row.Name, err = e.str("name", ""); err != nil {
			return nil, err
		}
		if row.Value, err = e.str("value", ""); err != nil {
			return nil, err
		}
		if row.Enabled, err = e.boolean("enabled", true); err != nil {
			return nil, err
		}
		rows = append(rows, row)
	}
	return rows, nil
}

func (r reader) bindings(key string) ([]VariableBinding, error) {
	elements, err := r.objects(key)
	if err != nil {
		return nil, err
	}
	bindings := make([]VariableBinding, 0, len(elements))
	for _, e := range elements {
		var b VariableBinding
		if b.ID, err = e.id("id"); err != nil {
			return nil, err
		}
		if b.Name, err = e.str("name", ""); err != nil {
			return nil, err
		}
		if b.Enabled, err = e.boolean("enabled", true); err != nil {
			return nil, err
		}
		if b.Description, err = e.str("description", ""); err != nil {
			return nil, err
		}
		if b.Secret, err = e.boolean("secret", false); err != nil {
			return nil, err
		}
		if !b.Secret {
			if b.Value, err = e.str("value", ""); err != nil {
				return nil, err
			}
		}
		bindings = append(bindings, b)
	}
	return bindings, nil
}
