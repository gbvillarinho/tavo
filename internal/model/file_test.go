package model

import (
	"errors"
	"reflect"
	"slices"
	"strings"
	"testing"
)

var (
	collectionID = MustParseID("0B6F2C1E-3D8A-4E5B-9C7D-1A2B3C4D5E6F")
	requestID    = MustParseID("E452DF96-94C7-4667-B746-4B98C21E2211")
)

func listUsers() RequestDocument {
	return RequestDocument{
		ID: requestID, Name: "List users", Order: 1024, Auth: Auth{AuthInherit},
		HTTP: HTTPRequest{
			Method: "GET", URL: "http://127.0.0.1:8080/v1/users",
			Query:   []KeyValue{{Name: "limit", Value: "20", Enabled: true}, {Name: "tag", Value: "a", Enabled: false}},
			Headers: []KeyValue{{Name: "Accept", Value: "application/json", Enabled: true}},
			Body:    Body{Type: BodyNone},
		},
	}
}

// The exact bytes the Swift app's golden test pinned (CollectionStoreTests.savedFilesHaveTheCanonicalFormat).
func TestCanonicalBytesMatchTheSwiftApp(t *testing.T) {
	collection, err := MarshalCollection(CollectionManifest{ID: collectionID, Name: "Identity API", Auth: Auth{AuthNone}})
	if err != nil {
		t.Fatal(err)
	}
	wantCollection := `{
  "auth" : {
    "type" : "none"
  },
  "id" : "0B6F2C1E-3D8A-4E5B-9C7D-1A2B3C4D5E6F",
  "name" : "Identity API",
  "schemaVersion" : 1,
  "variables" : [

  ]
}
`
	if string(collection) != wantCollection {
		t.Errorf("collection.json\n got: %q\nwant: %q", collection, wantCollection)
	}

	request, err := MarshalRequest(listUsers())
	if err != nil {
		t.Fatal(err)
	}
	wantRequest := `{
  "auth" : {
    "type" : "inherit"
  },
  "http" : {
    "body" : {
      "type" : "none"
    },
    "headers" : [
      {
        "enabled" : true,
        "name" : "Accept",
        "value" : "application/json"
      }
    ],
    "method" : "GET",
    "query" : [
      {
        "enabled" : true,
        "name" : "limit",
        "value" : "20"
      },
      {
        "enabled" : false,
        "name" : "tag",
        "value" : "a"
      }
    ],
    "url" : "http://127.0.0.1:8080/v1/users"
  },
  "id" : "E452DF96-94C7-4667-B746-4B98C21E2211",
  "name" : "List users",
  "order" : 1024,
  "protocol" : "http",
  "schemaVersion" : 1
}
`
	if string(request) != wantRequest {
		t.Errorf("request file\n got: %q\nwant: %q", request, wantRequest)
	}
}

func TestHandWrittenMinimalFilesLoadWithDefaults(t *testing.T) {
	manifest, unknown, err := ReadCollection([]byte(`{"schemaVersion": 1, "id": "0b6f2c1e-3d8a-4e5b-9c7d-1a2b3c4d5e6f", "name": "API"}`))
	if err != nil || len(unknown) > 0 {
		t.Fatalf("collection: %v %v", err, unknown)
	}
	if manifest.ID != collectionID || manifest.Auth.Type != AuthNone || manifest.Variables == nil {
		t.Errorf("collection defaults: %+v", manifest)
	}

	request, unknown, err := ReadRequest([]byte(`{"schemaVersion": 1, "id": "e452df96-94c7-4667-b746-4b98c21e2211", "protocol": "http", "http": {"url": "http://x/"}}`))
	if err != nil || len(unknown) > 0 {
		t.Fatalf("request: %v %v", err, unknown)
	}
	want := RequestDocument{ID: requestID, Auth: Auth{AuthInherit}, HTTP: HTTPRequest{Method: "GET", URL: "http://x/", Query: []KeyValue{}, Headers: []KeyValue{}, Body: Body{Type: BodyNone}}}
	if !reflect.DeepEqual(request, want) {
		t.Errorf("request defaults\n got: %+v\nwant: %+v", request, want)
	}
}

func TestRoundTripKeepsEveryField(t *testing.T) {
	doc := RequestDocument{ID: NewID(), Name: "Create — “ünïcode” order", Order: 2048, Auth: Auth{AuthNone}, Description: "Notes",
		HTTP: HTTPRequest{Method: "POST", URL: "http://127.0.0.1:8080/orders",
			Query:   []KeyValue{{"a", "1", true}, {"a", "2", true}, {"empty", "", true}, {"off", "x", false}},
			Headers: []KeyValue{{"X-Tag", "1", true}, {"x-tag", "2", true}, {"", "", true}},
			Body:    Body{Type: BodyText, Text: "{\n  \"emoji\": \"🙂\", \"quote\": \"\\\"\"\n}", ContentType: "application/json"}}}
	data, err := MarshalRequest(doc)
	if err != nil {
		t.Fatal(err)
	}
	got, unknown, err := ReadRequest(data)
	if err != nil || len(unknown) > 0 || !reflect.DeepEqual(got, doc) {
		t.Errorf("round trip: %v %v\n got: %+v\nwant: %+v", err, unknown, got, doc)
	}

	env := EnvironmentDocument{ID: NewID(), Name: "Production", Order: 1024, ConfirmBeforeSending: true, Variables: []VariableBinding{
		{ID: NewID(), Name: "base_url", Value: "https://api.example.test", Enabled: true},
		{ID: NewID(), Name: "token", Secret: true, Enabled: true, Description: "In the Keychain"},
	}}
	data, err = MarshalEnvironment(env)
	if err != nil {
		t.Fatal(err)
	}
	gotEnv, unknown, err := ReadEnvironment(data)
	if err != nil || len(unknown) > 0 || !reflect.DeepEqual(gotEnv, env) {
		t.Errorf("environment round trip: %v %v\n got: %+v", err, unknown, gotEnv)
	}
}

func TestUnreadableFiles(t *testing.T) {
	cases := map[string]string{
		"malformed JSON":         `{"schemaVersion": 1, "id": `,
		"missing schema version": `{"id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http"}`,
		"unsupported protocol":   `{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "grpc"}`,
		"unsupported body":       `{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http", "http": {"body": {"type": "multipart"}}}`,
		"unsupported auth":       `{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http", "auth": {"type": "oauth2"}}`,
		"not an object":          `[]`,
		"missing id":             `{"schemaVersion": 1, "protocol": "http"}`,
		"invalid id":             `{"schemaVersion": 1, "id": "nope", "protocol": "http"}`,
		"wrong type":             `{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http", "http": {"query": [{"enabled": "yes"}]}}`,
		"fractional order":       `{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http", "order": 1.5}`,
	}
	for name, contents := range cases {
		t.Run(name, func(t *testing.T) {
			_, _, err := ReadRequest([]byte(contents))
			var invalid *InvalidFileError
			if !errors.As(err, &invalid) {
				t.Fatalf("got %v, want InvalidFileError", err)
			}
		})
	}

	_, _, err := ReadRequest([]byte(`{"schemaVersion": 2, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http"}`))
	var newer *NewerSchemaError
	if !errors.As(err, &newer) || newer.Version != 2 {
		t.Errorf("newer schema: got %v", err)
	}
}

func TestErrorMessagesNameTheLocation(t *testing.T) {
	_, _, err := ReadRequest([]byte(`{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http", "http": {"query": [{"enabled": "yes"}]}}`))
	if err == nil || err.Error() != "Unexpected value at “http.query.[0].enabled”" {
		t.Errorf("got %v", err)
	}
	_, _, err = ReadRequest([]byte(`{"schemaVersion": 1, "protocol": "http"}`))
	if err == nil || err.Error() != "Missing “id”" {
		t.Errorf("got %v", err)
	}
}

func TestUnknownKeysAreReported(t *testing.T) {
	_, unknown, err := ReadRequest([]byte(`{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http", "http": {"url": "http://x/", "settings": {"timeout": 5}}, "docs": "kept"}`))
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"docs", "http.settings"}; !slices.Equal(unknown, want) {
		t.Errorf("got %v, want %v", unknown, want)
	}
	// A secret binding must not carry a value: such a file is read-only rather than silently dropping it.
	_, unknown, err = ReadEnvironment([]byte(`{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "variables": [{"id": "0B6F2C1E-3D8A-4E5B-9C7D-1A2B3C4D5E6F", "name": "token", "secret": true, "value": "leaked"}]}`))
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"variables[0].value"}; !slices.Equal(unknown, want) {
		t.Errorf("got %v, want %v", unknown, want)
	}
}

func TestDescriptionIsWrittenOnlyWhenPresent(t *testing.T) {
	data, _ := MarshalFolder(FolderManifest{ID: requestID, Name: "Users", Order: 1024, Auth: Auth{AuthInherit}})
	if strings.Contains(string(data), "description") {
		t.Error("empty description was written")
	}
	data, _ = MarshalFolder(FolderManifest{ID: requestID, Name: "Users", Auth: Auth{AuthInherit}, Description: "Admin endpoints"})
	got, _, err := ReadFolder(data)
	if err != nil || got.Description != "Admin endpoints" {
		t.Errorf("got %+v %v", got, err)
	}
}

func TestSensitiveValues(t *testing.T) {
	r := HTTPRequest{
		Query:   []KeyValue{{"access_token", "test-query-token", true}, {"page", "1", true}, {"author", "ada", true}},
		Headers: []KeyValue{{"Authorization", "Bearer test-token", true}, {"X-Api-Key", "", true}, {"Cookie", "{{session}}", true}, {"Authorization", "Bearer {{token}}", false}},
	}
	want := []string{"Authorization (header)", "access_token (query parameter)", "author (query parameter)"}
	if got := r.SensitiveFieldNames(); !slices.Equal(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
	stripped := r.RemovingSensitiveValues()
	if stripped.Headers[0].Value != "" || stripped.Query[0].Value != "" || stripped.Query[1].Value != "1" ||
		stripped.Headers[2].Value != "{{session}}" || stripped.Headers[3].Value != "Bearer {{token}}" {
		t.Errorf("stripped: %+v", stripped)
	}
	if r.Headers[0].Value == "" {
		t.Error("the original was modified")
	}
}

func TestHoldsLiteralCredential(t *testing.T) {
	cases := map[string]bool{
		"":                          false,
		"abc":                       true,
		"{{token}}":                 false,
		"Bearer {{token}}":          false,
		"Bearer\t{{token}}":         false,
		"{{a}}:{{b}}":               true,
		"Bearer x{{token}}":         true,
		"Authorizationxx {{token}}": true, // more than 12 letters is not a scheme word
	}
	for value, want := range cases {
		if got := HoldsLiteralCredential(value); got != want {
			t.Errorf("%q: got %v, want %v", value, got, want)
		}
	}
}

func TestSensitiveNamesReportsOnlyNewOrChangedCredentials(t *testing.T) {
	id, other := NewID(), NewID()
	previous := []VariableBinding{{ID: id, Name: "token", Value: "old-value", Enabled: true}}
	unchanged := []VariableBinding{{ID: id, Name: "token", Value: "old-value", Enabled: true}, {ID: other, Name: "host", Value: "x", Enabled: true}}
	if got := SensitiveNames(unchanged, previous); len(got) != 0 {
		t.Errorf("unchanged: %v", got)
	}
	changed := []VariableBinding{{ID: id, Name: "token", Value: "new-value", Enabled: true}, {ID: other, Name: "api_key", Secret: true}}
	if got := SensitiveNames(changed, previous); !slices.Equal(got, []string{"token"}) {
		t.Errorf("changed: %v", got)
	}
}

func TestIDsAreWrittenUppercaseAndReadInAnyCase(t *testing.T) {
	id := MustParseID("e452df96-94c7-4667-b746-4b98c21e2211")
	if id != requestID || id.String() != "E452DF96-94C7-4667-B746-4B98C21E2211" {
		t.Errorf("got %v", id)
	}
	if _, err := ParseID("E452DF96-94C7-4667-B746-4B98C21E221"); err == nil {
		t.Error("short id accepted")
	}
	a, b := NewID(), NewID()
	if a == b || a.String()[14] != '4' {
		t.Errorf("NewID: %v %v", a, b)
	}
}
