package transport_test

import (
	"os/exec"
	"runtime"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/testsupport"
	"github.com/gbvillarinho/tavo/internal/transport"
	"github.com/gbvillarinho/tavo/internal/variables"
)

const preamble = "curl -q --globoff --proto '=http,https' --proto-redir '=http,https' --location --max-redirs 10"

func row(name, value string) model.KeyValue {
	return model.KeyValue{Name: name, Value: value, Enabled: true}
}

// runInShell runs command with /bin/sh, as a user pasting it into a terminal would.
func runInShell(t *testing.T, command string) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("snippets are written for POSIX shells")
	}
	out, err := exec.Command("/bin/sh", "-c", command+" --silent --show-error --output /dev/null").CombinedOutput()
	if err != nil {
		t.Fatalf("%v: %s", err, out)
	}
}

func TestCurlCommandSendsWhatTavoWouldSend(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	// Values a shell would otherwise expand or split, a body starting with @ (a file for --data), and
	// rows Tavo doesn't send.
	body := "@not-a-file {\n  \"quote\": \"it's $HOME `whoami` \\\\ ok\"\n}"
	request := model.HTTPRequest{
		Method: "PATCH", URL: server.URL + "/books/1",
		Query: []model.KeyValue{row("q", "a b&c"), {Name: "off", Value: "1"}},
		Headers: []model.KeyValue{
			row("Authorization", "Bearer it's-$TOKEN"), row("X-Empty", ""), {Name: "X-Disabled", Value: "1"},
		},
		Body: model.Body{Type: model.BodyText, Text: body, ContentType: "application/json"},
	}
	runInShell(t, transport.Snippet(request, transport.Curl))

	received := server.Requests()[0]
	if received.Method != "PATCH" || received.Target != "/books/1?q=a%20b%26c" || string(received.Body) != body {
		t.Fatal(received.Method, received.Target, string(received.Body))
	}
	for name, want := range map[string][]string{
		"Authorization": {"Bearer it's-$TOKEN"}, "X-Empty": {""}, "X-Disabled": nil, "Content-Type": {"application/json"},
	} {
		if got := received.Values(name); !slices.Equal(got, want) {
			t.Errorf("%s: %q", name, got)
		}
	}
}

func TestCurlHeadUsesHeadOption(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	runInShell(t, transport.Snippet(model.HTTPRequest{Method: "HEAD", URL: server.URL + "/"}, transport.Curl))
	if got := server.Requests(); len(got) != 1 || got[0].Method != "HEAD" {
		t.Fatalf("%+v", got)
	}
}

func check(t *testing.T, request model.HTTPRequest, format transport.SnippetFormat, want string) {
	t.Helper()
	if got := transport.Snippet(request, format); got != want {
		t.Errorf("%s:\n%s\nwant:\n%s", format, got, want)
	}
}

func TestFormatsAreReadableOneOptionPerLine(t *testing.T) {
	request := model.HTTPRequest{
		Method: "POST", URL: "https://api.example.test/books",
		Headers: []model.KeyValue{row("Accept", "application/json")},
		Body:    model.Body{Type: model.BodyText, Text: `{"title":"Dune"}`, ContentType: "application/json"},
	}
	check(t, request, transport.Curl, strings.Join([]string{
		preamble, "--url 'https://api.example.test/books'", "-H 'Accept: application/json'",
		"-H 'Content-Type: application/json'", `--data-raw '{"title":"Dune"}'`,
	}, " \\\n  "))
	check(t, request, transport.HTTPie, strings.Join([]string{
		"http POST 'https://api.example.test/books'", "'Accept:application/json'", "'Content-Type:application/json'", `--raw '{"title":"Dune"}'`,
	}, " \\\n  "))
}

func TestPlainGetHasNoMethodOption(t *testing.T) {
	request := model.HTTPRequest{Method: "GET", URL: "https://api.example.test/books", Query: []model.KeyValue{row("page", "2")}}
	check(t, request, transport.Curl, preamble+" \\\n  --url 'https://api.example.test/books?page=2'")
	check(t, request, transport.HTTPie, "http GET 'https://api.example.test/books?page=2'")
}

func TestHttpieEmptyAndEqualsLeadingHeaderValues(t *testing.T) {
	request := model.HTTPRequest{Method: "GET", URL: "https://api.example.test/", Headers: []model.KeyValue{row("X-Empty", ""), row("X-Eq", "=1")}}
	check(t, request, transport.HTTPie, "http GET 'https://api.example.test/' \\\n  'X-Empty;' \\\n  'X-Eq:\\=1'")
}

func TestUnresolvedURLIsWrittenAsTyped(t *testing.T) {
	request := model.HTTPRequest{Method: "GET", URL: "{{HOST}}/books", Query: []model.KeyValue{row("q", "x y")}}
	check(t, request, transport.Curl, preamble+" \\\n  --url '{{HOST}}/books?q=x%20y'")
}

func TestSecretsBecomeNamedPlaceholdersWithoutTheirValue(t *testing.T) {
	context := variables.Context{Definitions: []variables.Definition{
		{Name: "TOKEN", Value: "s3cr3t-value", ValueKind: variables.SecretTextValue, Enabled: true},
		{Name: "HOST", Value: "https://api.example.test", Enabled: true},
	}}
	request := model.HTTPRequest{Method: "GET", URL: "{{HOST}}/me", Headers: []model.KeyValue{row("Authorization", "Bearer {{TOKEN}}")}}

	resolution := context.ResolveRequestWithSecretPlaceholders(request, nil)
	snippet := transport.Snippet(resolution.Display, transport.Curl)
	want := preamble + " \\\n  --url 'https://api.example.test/me' \\\n  -H 'Authorization: Bearer {{TOKEN}}'"
	if snippet != want || strings.Contains(snippet, "s3cr3t-value") {
		t.Fatal(snippet)
	}
	// What is sent is unchanged.
	if got := resolution.Request.Headers[0].Value; got != "Bearer s3cr3t-value" {
		t.Fatal(got)
	}
	// Elsewhere secrets are still masked.
	if got := context.ResolveRequest(request, nil).Display.Headers[0].Value; got != "Bearer "+variables.Mask {
		t.Fatal(got)
	}
}
