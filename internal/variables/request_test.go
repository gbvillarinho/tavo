package variables

import (
	"context"
	"encoding/json"
	"maps"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/testsupport"
	"github.com/gbvillarinho/tavo/internal/transport"
)

// Substitution in request fields, checked against what actually arrives over TCP.

const testSecret = `s3cr3t"\`

func requestContext(values map[string]string, secrets ...string) Context {
	dynamic := NewDynamicValues(time.Now(), model.NewID())
	c := Context{Dynamic: &dynamic}
	for _, name := range slices.Sorted(maps.Keys(values)) {
		c.Definitions = append(c.Definitions, Definition{Name: name, Value: values[name], Enabled: true, Source: Source{Kind: SourceCollection}})
	}
	for _, name := range secrets {
		c.Definitions = append(c.Definitions, Definition{Name: name, Value: testSecret, ValueKind: SecretTextValue, Enabled: true, Source: Source{Kind: SourceCollection}})
	}
	return c
}

func execute(request model.HTTPRequest) transport.Execution {
	return transport.NewExecutor().Execute(context.Background(), request)
}

// send resolves the request, with BASE standing for the server, sends it and returns what arrived.
func send(t *testing.T, request model.HTTPRequest, c Context) (RequestResolution, testsupport.Captured) {
	t.Helper()
	server := testsupport.NewServer(t, nil)
	request.URL = strings.ReplaceAll(request.URL, "BASE", server.URL)
	resolution := c.ResolveRequest(request, nil)
	if !resolution.CanSend() {
		t.Fatalf("resolution: %v", resolution.Problems)
	}
	if execution := execute(resolution.Request); execution.Failure != nil {
		t.Fatalf("send: %v", execution.Failure.Message)
	}
	return resolution, server.Requests()[0]
}

func row(name, value string) model.KeyValue {
	return model.KeyValue{Name: name, Value: value, Enabled: true}
}

func textBody(text, contentType string) model.Body {
	return model.Body{Type: model.BodyText, Text: text, ContentType: contentType}
}

func TestABaseURLIsInsertedAsIsAndPathValuesAreEncodedOnce(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	c := requestContext(map[string]string{"base": server.URL + "/api", "id": "a b/c?d#e%zz", "done": "x%2Fy"})
	execute(c.ResolveRequest(model.HTTPRequest{Method: "GET", URL: "{{base}}/items/{{id}}/{{done}}"}, nil).Request)
	if got := server.Requests()[0].Target; got != "/api/items/a%20b/c%3Fd%23e%25zz/x%2Fy" {
		t.Fatal(got)
	}
}

func TestQueryValuesAreEncodedExactlyOnce(t *testing.T) {
	_, captured := send(t, model.HTTPRequest{Method: "GET", URL: "BASE/search", Query: []model.KeyValue{
		row("q", "{{term}}"), row("{{key}}", "1"), {Name: "off", Value: "{{missing}}"},
	}}, requestContext(map[string]string{"term": "a&b=c ü 100%", "key": "k=v"}))
	if captured.Target != "/search?q=a%26b=c%20%C3%BC%20100%25&k%3Dv=1" {
		t.Fatal(captured.Target)
	}
}

func TestADisabledRowNeverBlocksSending(t *testing.T) {
	r := requestContext(nil).ResolveRequest(model.HTTPRequest{URL: "http://x/", Headers: []model.KeyValue{{Name: "X", Value: "{{missing}}"}}}, nil)
	if !r.CanSend() {
		t.Fatal(r.Problems)
	}
}

func TestALineBreakFromAVariableCannotInjectAHeader(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	r := requestContext(map[string]string{"v": "ok\r\nX-Injected: 1"}).ResolveRequest(
		model.HTTPRequest{Method: "GET", URL: server.URL + "/", Headers: []model.KeyValue{row("X-Value", "{{v}}")}}, nil)
	execution := execute(r.Request)
	if execution.Failure == nil || execution.Failure.Category != transport.InvalidConfiguration {
		t.Fatalf("failure: %+v", execution.Failure)
	}
	if len(server.Requests()) != 0 {
		t.Fatal("the server received a request")
	}
}

func TestJsonBodiesEscapeValuesInsideStringsOnly(t *testing.T) {
	body := `{"name": "{{name}}", "count": {{count}}, "token": "{{token}}"}`
	resolution, captured := send(t, model.HTTPRequest{Method: "POST", URL: "BASE/", Body: textBody(body, "application/json")},
		requestContext(map[string]string{"name": "Ada \"the\" \\ first\nline", "count": "3"}, "token"))
	var object struct {
		Name, Token string
		Count       int
	}
	if err := json.Unmarshal(captured.Body, &object); err != nil {
		t.Fatal(err, string(captured.Body))
	}
	if object.Name != "Ada \"the\" \\ first\nline" || object.Count != 3 || object.Token != testSecret {
		t.Fatalf("%+v", object)
	}
	if len(resolution.Warnings) != 0 || strings.Contains(resolution.Display.Body.Text, "s3cr3t") {
		t.Fatalf("warnings %q, display %q", resolution.Warnings, resolution.Display.Body.Text)
	}
}

func TestInvalidJSONAfterSubstitutionIsAWarningNotAChange(t *testing.T) {
	resolution, captured := send(t, model.HTTPRequest{Method: "POST", URL: "BASE/", Body: textBody(`{"a": {{v}}}`, "application/json")},
		requestContext(map[string]string{"v": "not json"}))
	if !slices.Equal(resolution.Warnings, []string{"The body is not valid JSON after variable substitution."}) {
		t.Fatal(resolution.Warnings)
	}
	if string(captured.Body) != `{"a": not json}` {
		t.Fatal(string(captured.Body))
	}
}

func TestTextBodiesAreSubstitutedRaw(t *testing.T) {
	_, captured := send(t, model.HTTPRequest{Method: "POST", URL: "BASE/", Body: textBody(`say "{{v}}" \{{literal}}`, "text/plain")},
		requestContext(map[string]string{"v": `a"b`}))
	if string(captured.Body) != `say "a"b" {{literal}}` {
		t.Fatal(string(captured.Body))
	}
}

// VAR-01: the preview the user inspects is what is sent, for every observable field.
func TestThePreviewMatchesTheCapturedRequest(t *testing.T) {
	request := model.HTTPRequest{
		Method: "PUT", URL: "BASE/users/{{id}}",
		Query:   []model.KeyValue{row("v", "{{version}}")},
		Headers: []model.KeyValue{row("X-Trace", "{{$uuid}}"), row("Accept", "{{accept}}")},
		Body:    textBody(`{"at": "{{$timestamp}}", "trace": "{{$uuid}}"}`, "application/json"),
	}
	resolution, captured := send(t, request, requestContext(map[string]string{"id": "42", "version": "2", "accept": "application/json"}))
	preview := resolution.Display
	if captured.Target != "/users/42?v=2" {
		t.Fatal(captured.Target)
	}
	for i, name := range []string{"X-Trace", "Accept"} {
		if !slices.Equal(captured.Values(name), []string{preview.Headers[i].Value}) {
			t.Fatal(name, captured.Values(name), preview.Headers[i].Value)
		}
	}
	if string(captured.Body) != preview.Body.Text {
		t.Fatal(string(captured.Body), preview.Body.Text)
	}
	// One value per dynamic token per snapshot.
	if !strings.Contains(preview.Body.Text, preview.Headers[0].Value) {
		t.Fatal("two values for {{$uuid}}")
	}
}

// What Tavo reports about a sent request (URL, sent headers, errors) hides secrets in whatever encoding
// they were sent in; plain values stay readable.
func TestReportsAboutTheSentRequestRedactSecretsInEveryForm(t *testing.T) {
	resolution, captured := send(t, model.HTTPRequest{
		Method: "GET", URL: "BASE/items/{{token}}", Query: []model.KeyValue{row("key", "{{token}}")},
		Headers: []model.KeyValue{row("X-Plain", "{{plain}}"), row("X-Key", "{{token}}")},
	}, requestContext(map[string]string{"plain": "visible"}, "token"))
	sent := captured.Target
	for name, values := range captured.Header {
		sent += " " + name + ": " + strings.Join(values, "; ")
	}
	if !strings.Contains(sent, "s3cr3t") {
		t.Fatal(sent)
	}
	redacted := resolution.Redact(sent)
	if strings.Contains(redacted, "s3cr3t") || !strings.Contains(redacted, "visible") || !strings.Contains(redacted, Mask) {
		t.Fatal(redacted)
	}
}
