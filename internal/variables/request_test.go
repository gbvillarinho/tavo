package variables

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
)

func requestContext(values map[string]string, secrets ...string) Context {
	c := Context{Dynamic: &DynamicValues{UUID: "fixed-uuid", Timestamp: "1765000000", ISOTimestamp: "2025-12-06T05:46:40Z"}}
	for name, value := range values {
		c.Definitions = append(c.Definitions, Definition{Name: name, Value: value, Enabled: true})
	}
	for _, name := range secrets {
		c.Definitions = append(c.Definitions, Definition{Name: name, Value: `s3cr3t"\`, ValueKind: SecretTextValue, Enabled: true})
	}
	return c
}

type capturedRequest struct {
	target  string
	headers http.Header
	body    string
}

// Test-only sender: transport is ported separately; all network traffic stays on loopback.
func pipeClient(captures chan<- capturedRequest) *http.Client {
	transport := &http.Transport{DisableKeepAlives: true, DialContext: func(context.Context, string, string) (net.Conn, error) {
		client, server := net.Pipe()
		go func() {
			defer server.Close()
			request, err := http.ReadRequest(bufio.NewReader(server))
			if err != nil {
				return
			}
			body, err := io.ReadAll(request.Body)
			if err != nil {
				return
			}
			captures <- capturedRequest{request.URL.RequestURI(), request.Header.Clone(), string(body)}
			fmt.Fprint(server, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
		}()
		return client, nil
	}}
	return &http.Client{Transport: transport}
}

func sendResolved(t *testing.T, req model.HTTPRequest, c Context) (RequestResolution, capturedRequest) {
	t.Helper()
	captures := make(chan capturedRequest, 1)
	client := pipeClient(captures)
	req.URL = strings.ReplaceAll(req.URL, "BASE", "http://example.test")
	for i := range c.Definitions {
		c.Definitions[i].Value = strings.ReplaceAll(c.Definitions[i].Value, "BASE", "http://example.test")
	}
	result := c.ResolveRequest(req, nil)
	if !result.CanSend() {
		t.Fatalf("resolution: %+v", result.Problems)
	}
	url := result.Request.URL
	sep := "?"
	if strings.Contains(url, "?") {
		sep = "&"
	}
	for _, row := range result.Request.Query {
		if row.Enabled {
			url += sep + percentEncode(row.Name, "-._~!$'()*+,;:@/?", true) + "=" + encodeQueryValue(row.Value)
			sep = "&"
		}
	}
	method := result.Request.Method
	if method == "" {
		method = "GET"
	}
	request, err := http.NewRequest(method, url, strings.NewReader(result.Request.Body.Text))
	if err != nil {
		t.Fatal(err)
	}
	for _, h := range result.Request.Headers {
		if h.Enabled {
			request.Header.Add(h.Name, h.Value)
		}
	}
	response, err := client.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	response.Body.Close()
	return result, <-captures
}
func row(name, value string) model.KeyValue {
	return model.KeyValue{Name: name, Value: value, Enabled: true}
}
func TestABaseURLIsInsertedAsIsAndPathValuesAreEncodedOnce(t *testing.T) {
	r, c := sendResolved(t, model.HTTPRequest{URL: "{{base}}/items/{{id}}/{{done}}"}, requestContext(map[string]string{"base": "BASE/api", "id": "a b/c?d#e%zz", "done": "x%2Fy"}))
	if c.target != "/api/items/a%20b/c%3Fd%23e%25zz/x%2Fy" {
		t.Fatal(r, c.target)
	}
}
func TestQueryValuesAreEncodedExactlyOnce(t *testing.T) {
	_, c := sendResolved(t, model.HTTPRequest{URL: "BASE/search", Query: []model.KeyValue{row("q", "{{term}}"), row("{{key}}", "1"), {Name: "off", Value: "{{missing}}"}}}, requestContext(map[string]string{"term": "a&b=c ü 100%", "key": "k=v"}))
	if c.target != "/search?q=a%26b=c%20%C3%BC%20100%25&k%3Dv=1" {
		t.Fatal(c.target)
	}
}
func TestADisabledRowNeverBlocksSending(t *testing.T) {
	r := requestContext(nil).ResolveRequest(model.HTTPRequest{URL: "http://x/", Headers: []model.KeyValue{{Name: "X", Value: "{{missing}}"}}}, nil)
	if !r.CanSend() {
		t.Fatal(r.Problems)
	}
	r = requestContext(nil).ResolveRequest(model.HTTPRequest{URL: "http://x/{{missing}}"}, nil)
	if r.CanSend() {
		t.Fatal("unresolved variable accepted")
	}
}
func TestALineBreakFromAVariableCannotInjectAHeader(t *testing.T) {
	captures := make(chan capturedRequest, 1)
	client := pipeClient(captures)
	r := requestContext(map[string]string{"v": "ok\r\nX-Injected: 1"}).ResolveRequest(model.HTTPRequest{URL: "http://example.test/", Headers: []model.KeyValue{row("X-Value", "{{v}}")}}, nil)
	req, _ := http.NewRequest("GET", r.Request.URL, nil)
	req.Header.Set("X-Value", r.Request.Headers[0].Value)
	if _, err := client.Do(req); err == nil {
		t.Fatal("invalid header accepted")
	}
	select {
	case <-captures:
		t.Fatal("server received request")
	default:
	}
}

func TestJsonBodiesEscapeValuesInsideStringsOnly(t *testing.T) {
	r, c := sendResolved(t, model.HTTPRequest{Method: "POST", URL: "BASE/", Body: model.Body{Type: model.BodyText, Text: `{"name": "{{name}}", "count": {{count}}, "token": "{{token}}"}`, ContentType: "application/json"}}, requestContext(map[string]string{"name": "Ada \"the\" \\ first\nline", "count": "3"}, "token"))
	var obj map[string]any
	if err := json.Unmarshal([]byte(c.body), &obj); err != nil {
		t.Fatal(err)
	}
	if obj["name"] != "Ada \"the\" \\ first\nline" || obj["count"] != float64(3) || obj["token"] != `s3cr3t"\` || len(r.Warnings) != 0 || strings.Contains(r.Display.Body.Text, "s3cr3t") {
		t.Fatal(obj, r)
	}
}
func TestInvalidJSONAfterSubstitutionIsAWarningNotAChange(t *testing.T) {
	r, c := sendResolved(t, model.HTTPRequest{Method: "POST", URL: "BASE/", Body: model.Body{Type: model.BodyText, Text: `{"a": {{v}}}`, ContentType: "application/json"}}, requestContext(map[string]string{"v": "not json"}))
	if len(r.Warnings) != 1 || r.Warnings[0] != "The body is not valid JSON after variable substitution." || c.body != `{"a": not json}` {
		t.Fatal(r.Warnings, c.body)
	}
}
func TestTextBodiesAreSubstitutedRaw(t *testing.T) {
	_, c := sendResolved(t, model.HTTPRequest{Method: "POST", URL: "BASE/", Body: model.Body{Type: model.BodyText, Text: `say "{{v}}" \{{literal}}`, ContentType: "text/plain"}}, requestContext(map[string]string{"v": `a"b`}))
	if c.body != `say "a"b" {{literal}}` {
		t.Fatal(c.body)
	}
}
func TestThePreviewMatchesTheCapturedRequest(t *testing.T) {
	r, c := sendResolved(t, model.HTTPRequest{Method: "PUT", URL: "BASE/users/{{id}}", Query: []model.KeyValue{row("v", "{{version}}")}, Headers: []model.KeyValue{row("X-Trace", "{{$uuid}}"), row("Accept", "{{accept}}")}, Body: model.Body{Type: model.BodyText, Text: `{"at": "{{$timestamp}}", "trace": "{{$uuid}}"}`, ContentType: "application/json"}}, requestContext(map[string]string{"id": "42", "version": "2", "accept": "application/json"}))
	if c.target != "/users/42?v=2" || c.headers.Get("X-Trace") != r.Display.Headers[0].Value || c.headers.Get("Accept") != r.Display.Headers[1].Value || c.body != r.Display.Body.Text || !strings.Contains(c.body, r.Display.Headers[0].Value) {
		t.Fatal(r, c)
	}
}
func TestReportsAboutTheSentRequestRedactSecretsInEveryForm(t *testing.T) {
	r, c := sendResolved(t, model.HTTPRequest{URL: "BASE/items/{{token}}", Query: []model.KeyValue{row("key", "{{token}}")}, Headers: []model.KeyValue{row("X-Plain", "{{plain}}"), row("X-Key", "{{token}}")}}, requestContext(map[string]string{"plain": "visible"}, "token"))
	sent := c.target + " " + c.headers.Get("X-Plain") + " " + c.headers.Get("X-Key")
	redacted := r.Redact(sent)
	if !strings.Contains(sent, "s3cr3t") || strings.Contains(redacted, "s3cr3t") || !strings.Contains(redacted, "visible") || !strings.Contains(redacted, Mask) {
		t.Fatal(sent, redacted)
	}
	var b bytes.Buffer
	b.WriteString(escapeJSONString(`s3cr3t"\`))
	b.WriteByte(' ')
	b.WriteString(percentEncode(`s3cr3t"\`, "", false))
	if strings.Contains(r.Redact(b.String()), "s3cr3t") {
		t.Fatal(r.Redact(b.String()))
	}
}
