package transport_test

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/testsupport"
	"github.com/gbvillarinho/tavo/internal/transport"
)

// CurlExportTests.swift: the command itself. The export around it is tested in internal/interchange.

func curlText(t *testing.T, request model.HTTPRequest) string {
	t.Helper()
	command, err := transport.NewCurlCommand(request)
	if err != nil {
		t.Fatal(err)
	}
	return command.Text
}

func TestEachValueIsExactlyOneArgument(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the command is written for POSIX shells")
	}
	hostile := "it's $HOME `id` $(id) \\ \"q\" \n next line -- -X DELETE"
	oneLine := strings.ReplaceAll(hostile, "\n", " ")
	command := curlText(t, model.HTTPRequest{
		Method: "PATCH", URL: "https://api.example.test/a b",
		Headers: []model.KeyValue{row("X-Hostile", oneLine), row("X-Empty", "")},
		Body:    model.Body{Type: model.BodyText, Text: "@/etc/passwd " + hostile, ContentType: "text/plain"},
	})
	// A shell function in curl's place records the arguments the shell passes.
	file := filepath.Join(t.TempDir(), "argv")
	script := "curl() { printf '%s\\0' \"$@\" > " + transport.ShellQuote(file) + "; }; " + command
	if out, err := exec.Command("/bin/sh", "-c", script).CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	recorded := testsupport.ReadFile(t, file)
	got := strings.Split(strings.TrimSuffix(recorded, "\x00"), "\x00")
	want := []string{
		"-q", "--globoff", "--proto", "=http,https", "--proto-redir", "=http,https", "--location", "--max-redirs", "10",
		"-X", "PATCH", "--url", "https://api.example.test/a%20b",
		"-H", "X-Hostile: " + oneLine, "-H", "X-Empty;", "-H", "Content-Type: text/plain",
		"--data-raw", "@/etc/passwd " + hostile,
	}
	if !slices.Equal(got, want) {
		t.Errorf("arguments:\n%q\nwant:\n%q", got, want)
	}
}

func TestTheCommandSendsWhatTavoSendsAndIgnoresTheUsersCurlrc(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the command is written for POSIX shells")
	}
	server := testsupport.NewServer(t, nil)
	home := t.TempDir()
	// A planted configuration that would add a header and change the method.
	testsupport.WriteFile(t, filepath.Join(home, ".curlrc"), "header = \"X-Injected: 1\"\nrequest = \"DELETE\"\n")
	command := curlText(t, model.HTTPRequest{
		Method: "post", URL: server.URL + "/items/[1-2]/{a,b}",
		Query:   []model.KeyValue{row("q", "a b&c")},
		Headers: []model.KeyValue{row("X-Tag", "1"), row("x-tag", "2"), row("Cookie", "a=1"), row("Cookie", "b=2")},
		Body:    model.Body{Type: model.BodyText, Text: `{"n":1}`, ContentType: "application/json"},
	})
	shell := exec.Command("/bin/sh", "-c", command+" --silent --show-error --output /dev/null")
	shell.Env = []string{"HOME=" + home, "PATH=" + os.Getenv("PATH")}
	if out, err := shell.CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	requests := server.Requests()
	if len(requests) != 1 {
		t.Fatalf("no URL globbing: %+v", requests)
	}
	received := requests[0]
	if received.Method != "post" || received.Target != "/items/%5B1-2%5D/%7Ba,b%7D?q=a%20b%26c" || string(received.Body) != `{"n":1}` {
		t.Errorf("%s %s %s", received.Method, received.Target, received.Body)
	}
	// Repeated headers are separate lines, as Tavo sends them; cookies are joined.
	for name, want := range map[string][]string{"X-Injected": nil, "X-Tag": {"1", "2"}, "Cookie": {"a=1; b=2"}} {
		if got := received.Values(name); !slices.Equal(got, want) {
			t.Errorf("%s: %q", name, got)
		}
	}
}

func TestRequestsTavoCantSendAreRefused(t *testing.T) {
	const base = "https://api.example.test/"
	text := func(content string) model.Body {
		return model.Body{Type: model.BodyText, Text: content, ContentType: "text/plain"}
	}
	for _, request := range []model.HTTPRequest{
		{Method: "GET POST", URL: base},
		{Method: "GET", URL: base, Headers: []model.KeyValue{row("Bad Name", "1")}},
		{Method: "GET", URL: base, Headers: []model.KeyValue{row("X", "a\r\nInjected: 1")}},
		{Method: "GET", URL: base, Headers: []model.KeyValue{row("Authorization", "a"), row("authorization", "b")}},
		{Method: "HEAD", URL: base, Body: text("x")},
		{Method: "POST", URL: base, Body: text("a\x00b")},
		{Method: "GET", URL: "file:///etc/passwd"},
		{Method: "GET", URL: "{{base}}/a\nb"},
	} {
		if command, err := transport.NewCurlCommand(request); err == nil {
			t.Errorf("%+v became %s", request, command.Text)
		}
	}
}
