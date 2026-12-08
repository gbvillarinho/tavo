package transport

import (
	"context"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

// Everything here is checked against what a local server actually received. Tests keep the names of
// Swift's HTTPExecutorTests; where the expectation was a URLSession limitation, it now states what
// net/http does (ADR 0010 lists each change).

func testExecutor() Executor {
	e := NewExecutor()
	e.IdleTimeout, e.TotalTimeout = 5*time.Second, 10*time.Second
	return e
}

func run(request model.HTTPRequest) Execution {
	if request.Method == "" {
		request.Method = "GET"
	}
	return testExecutor().Execute(context.Background(), request)
}

func row(name, value string) model.KeyValue {
	return model.KeyValue{Name: name, Value: value, Enabled: true}
}

func off(name, value string) model.KeyValue { return model.KeyValue{Name: name, Value: value} }

func text(body, contentType string) model.Body {
	return model.Body{Type: model.BodyText, Text: body, ContentType: contentType}
}

func response(t *testing.T, e Execution) *Response {
	t.Helper()
	if e.Response == nil {
		t.Fatalf("no response: %+v", e.Failure)
	}
	return e.Response
}

func header(r *Response, name string) string {
	v, _ := lookup(r.Headers, name)
	return v
}

func equal(t *testing.T, what string, got, want []string) {
	t.Helper()
	if !slices.Equal(got, want) {
		t.Errorf("%s: got %q, want %q", what, got, want)
	}
}

// Query rows are sent in order, encoded once.
func TestQueryEncoding(t *testing.T) {
	cases := []struct {
		rows   []model.KeyValue
		target string
	}{
		{[]model.KeyValue{row("q", "hello world")}, "/search?q=hello%20world"},
		{[]model.KeyValue{row("a", "1"), row("a", "2")}, "/search?a=1&a=2"},
		{[]model.KeyValue{row("empty", "")}, "/search?empty="},
		{[]model.KeyValue{off("off", "x"), row("b", "2")}, "/search?b=2"},
		{[]model.KeyValue{row("v", "100%")}, "/search?v=100%25"},
		{[]model.KeyValue{row("v", "%41%2F")}, "/search?v=%41%2F"},
		{[]model.KeyValue{row("v", "a&b=c")}, "/search?v=a%26b=c"},
		{[]model.KeyValue{row("k=", "v")}, "/search?k%3D=v"},
		{[]model.KeyValue{row("v", "café")}, "/search?v=caf%C3%A9"},
		{[]model.KeyValue{row("v", "#frag")}, "/search?v=%23frag"},
		{[]model.KeyValue{row("filter[status]", "open")}, "/search?filter%5Bstatus%5D=open"},
		{[]model.KeyValue{row("v", "a+b")}, "/search?v=a+b"},
	}
	for _, c := range cases {
		t.Run(c.target, func(t *testing.T) {
			server := testsupport.NewServer(t, nil)
			if got := response(t, run(model.HTTPRequest{URL: server.URL + "/search", Query: c.rows})).StatusCode; got != 200 {
				t.Fatal(got)
			}
			equal(t, "target", []string{server.Requests()[0].Target}, []string{c.target})
		})
	}
}

func TestQueryInTheURLIsKeptAndFragmentIsNotSent(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	run(model.HTTPRequest{URL: server.URL + "/a b/c?x=1#section", Query: []model.KeyValue{row("y", "2")}})
	equal(t, "target", []string{server.Requests()[0].Target}, []string{"/a%20b/c?x=1&y=2"})
}

func TestMethodHeadersAndBodyArriveAsConfigured(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	body := `{"name":"Ada","tags":["x"]}`
	execution := run(model.HTTPRequest{
		Method: "PATCH", URL: server.URL + "/users/1",
		Headers: []model.KeyValue{row("Authorization", "Bearer test-token"), off("X-Disabled", "1")},
		Body:    text(body, "application/json"),
	})
	received := server.Requests()[0]
	if received.Method != "PATCH" || string(received.Body) != body {
		t.Fatal(received.Method, string(received.Body))
	}
	equal(t, "Content-Type", received.Values("Content-Type"), []string{"application/json"})
	equal(t, "Authorization", received.Values("Authorization"), []string{"Bearer test-token"})
	equal(t, "X-Disabled", received.Values("X-Disabled"), nil)
	equal(t, "User-Agent", received.Values("User-Agent"), []string{"Tavo/" + model.Version})
	equal(t, "warnings", execution.Warnings, nil)
}

func TestCustomMethodWithBody(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	run(model.HTTPRequest{Method: "PURGE", URL: server.URL + "/cache", Body: text("all", "text/plain")})
	received := server.Requests()
	if len(received) != 1 || received[0].Method != "PURGE" || string(received[0].Body) != "all" {
		t.Fatalf("%+v", received)
	}
}

func TestContentTypeHeaderWinsOverBodyTypeWithWarning(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	execution := run(model.HTTPRequest{
		Method: "POST", URL: server.URL + "/",
		Headers: []model.KeyValue{row("content-type", "application/vnd.api+json")},
		Body:    text("{}", "application/json"),
	})
	equal(t, "Content-Type", server.Requests()[0].Values("Content-Type"), []string{"application/vnd.api+json"})
	if len(execution.Warnings) != 1 {
		t.Fatal(execution.Warnings)
	}
}

// Contract change: repeated list headers are now separate lines. Cookie is still one line, which HTTP
// requires.
func TestRepeatedListHeaderIsSentAsOneLineWithWarning(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	execution := run(model.HTTPRequest{URL: server.URL + "/", Headers: []model.KeyValue{
		row("X-Tag", "a"), row("X-Other", "o"), row("x-tag", "b"), row("Cookie", "s=1"), row("Cookie", "t=2"),
	}})
	received := server.Requests()[0]
	equal(t, "X-Tag", received.Values("X-Tag"), []string{"a", "b"})
	equal(t, "Cookie", received.Values("Cookie"), []string{"s=1; t=2"})
	if len(execution.Warnings) != 1 {
		t.Fatal(execution.Warnings)
	}
}

func TestUserAgentCanBeReplaced(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	run(model.HTTPRequest{URL: server.URL + "/", Headers: []model.KeyValue{row("user-agent", "probe/1")}})
	equal(t, "User-Agent", server.Requests()[0].Values("User-Agent"), []string{"probe/1"})
}

// Documents what Tavo and net/http add. If a Go update changes this, update the HTTP spec.
func TestTransportAddsOnlyTheDocumentedHeaders(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	execution := run(model.HTTPRequest{URL: server.URL + "/"})
	want := []string{"accept", "accept-encoding", "host", "user-agent"}
	equal(t, "received", server.Requests()[0].Names(), want)
	var sent []string
	for _, h := range execution.Metrics.SentHeaders {
		sent = append(sent, strings.ToLower(h.Name))
	}
	// The report of what was sent matches what arrived.
	equal(t, "reported", sent, want)
}

// Documents how fields the transport manages behave.
func TestReservedHeaderBehavior(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	run(model.HTTPRequest{Method: "POST", URL: server.URL + "/", Headers: []model.KeyValue{
		row("Host", "api.example.test"), row("Connection", "close"), row("Proxy-Authorization", "Basic dGVzdA=="),
		row("Content-Length", "999"), row("Transfer-Encoding", "chunked"),
	}, Body: text("abc", "text/plain")})
	received := server.Requests()[0]
	equal(t, "Host", received.Values("Host"), []string{"api.example.test"})
	equal(t, "Connection", received.Values("Connection"), []string{"close"})
	equal(t, "Proxy-Authorization", received.Values("Proxy-Authorization"), []string{"Basic dGVzdA=="})
	equal(t, "Content-Length", received.Values("Content-Length"), []string{"3"})
	equal(t, "Transfer-Encoding", received.TransferEncoding, nil)
	if string(received.Body) != "abc" {
		t.Fatal(string(received.Body))
	}
}

// Invalid requests are explained and never sent.
func TestInvalidRequest(t *testing.T) {
	cases := map[string]func(url string) model.HTTPRequest{
		"method with a space": func(u string) model.HTTPRequest { return model.HTTPRequest{Method: "GET POST", URL: u} },
		"empty URL":           func(string) model.HTTPRequest { return model.HTTPRequest{URL: " "} },
		"missing scheme":      func(string) model.HTTPRequest { return model.HTTPRequest{URL: "localhost:8080/users"} },
		"unsupported scheme":  func(string) model.HTTPRequest { return model.HTTPRequest{URL: "ftp://127.0.0.1/file"} },
		"credentials in URL": func(u string) model.HTTPRequest {
			return model.HTTPRequest{URL: strings.Replace(u, "://", "://user:secret@", 1)}
		},
		"line break in header": func(u string) model.HTTPRequest {
			return model.HTTPRequest{URL: u, Headers: []model.KeyValue{row("X-A", "a\r\nX-Injected: 1")}}
		},
		"header value without name": func(u string) model.HTTPRequest {
			return model.HTTPRequest{URL: u, Headers: []model.KeyValue{row("", "orphan")}}
		},
		"invalid header name": func(u string) model.HTTPRequest {
			return model.HTTPRequest{URL: u, Headers: []model.KeyValue{row("X Bad", "1")}}
		},
		"repeated singleton header": func(u string) model.HTTPRequest {
			return model.HTTPRequest{URL: u, Headers: []model.KeyValue{row("Authorization", "a"), row("authorization", "b")}}
		},
	}
	for name, make := range cases {
		t.Run(name, func(t *testing.T) {
			server := testsupport.NewServer(t, nil)
			execution := run(make(server.URL + "/"))
			if f := execution.Failure; f == nil || f.Category != InvalidConfiguration || f.Message == "" {
				t.Fatalf("%+v %+v", f, execution.Response)
			}
			if len(server.Requests()) != 0 || execution.Metrics != nil {
				t.Fatal("something was sent")
			}
		})
	}
}

// Contract change (owner decision): a GET body is sent, with a warning that doesn't block.
func TestUrlSessionRefusesGETWithBody(t *testing.T) {
	for _, method := range []string{"GET", "HEAD"} {
		server := testsupport.NewServer(t, nil)
		execution := run(model.HTTPRequest{Method: method, URL: server.URL + "/", Body: text("{}", "application/json")})
		response(t, execution)
		if got := server.Requests(); len(got) != 1 || string(got[0].Body) != "{}" || got[0].Method != method {
			t.Fatalf("%+v", got)
		}
		equal(t, "warnings", execution.Warnings, []string{BodyWarning(method)})
	}
}

// HTTP error statuses are responses.
func TestErrorStatusIsAResponse(t *testing.T) {
	for _, status := range []int{400, 404, 500, 503} {
		server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply { return testsupport.Text("problem", status) })
		r := response(t, run(model.HTTPRequest{URL: server.URL + "/"}))
		if r.StatusCode != status || string(r.Body) != "problem" || header(r, "content-type") != "text/plain; charset=utf-8" {
			t.Fatalf("%d: %+v", status, r)
		}
	}
}

// Status codes are shown with their registered reason phrase (RFC 9110 / IANA).
func TestReasonPhrase(t *testing.T) {
	for status, phrase := range map[int]string{200: "OK", 404: "Not Found", 422: "Unprocessable Content", 429: "Too Many Requests", 299: ""} {
		server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply { return testsupport.Text("", status) })
		if got := response(t, run(model.HTTPRequest{URL: server.URL + "/"})).Reason; got != phrase {
			t.Errorf("%d: %q", status, got)
		}
	}
}

func TestBearerChallengeIsAnOrdinaryResponse(t *testing.T) {
	server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply {
		return testsupport.Text("expired", 401, [2]string{"WWW-Authenticate", `Bearer error="invalid_token"`})
	})
	r := response(t, run(model.HTTPRequest{URL: server.URL + "/"}))
	if r.StatusCode != 401 || string(r.Body) != "expired" || len(server.Requests()) != 1 {
		t.Fatalf("%+v", r)
	}
}

// 401 challenges are reported once, never resent. Contract change: their body is now available.
func TestChallengeIsNotResent(t *testing.T) {
	for _, scheme := range []string{`Basic realm="test"`, `Digest realm="test", nonce="n", qop="auth"`, "Negotiate", "NTLM"} {
		server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply {
			return testsupport.Text("denied", 401, [2]string{"WWW-Authenticate", scheme})
		})
		r := response(t, run(model.HTTPRequest{Method: "POST", URL: server.URL + "/orders", Body: text("{}", "application/json")}))
		if r.StatusCode != 401 || header(r, "WWW-Authenticate") != scheme || string(r.Body) != "denied" {
			t.Fatalf("%s: %+v", scheme, r)
		}
		if got := server.Requests(); len(got) != 1 || got[0].Values("Authorization") != nil {
			t.Fatalf("%s: %+v", scheme, got)
		}
	}
}

func TestRefusedConnectionIsAConnectionFailure(t *testing.T) {
	address := fmt.Sprintf("127.0.0.1:%d", testsupport.UnusedPort(t))
	execution := run(model.HTTPRequest{URL: "http://" + address + "/"})
	if f := execution.Failure; f == nil || f.Category != Connection || !strings.Contains(f.Message, address) {
		t.Fatalf("%+v", f)
	}
}

func TestSilentServerTimesOut(t *testing.T) {
	server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply { return testsupport.Reply{Withhold: true} })
	e := testExecutor()
	e.IdleTimeout = 500 * time.Millisecond
	execution := e.Execute(context.Background(), model.HTTPRequest{Method: "GET", URL: server.URL + "/"})
	if f := execution.Failure; f == nil || f.Category != Timeout {
		t.Fatalf("%+v", f)
	}
}

func TestCancellingTheTaskCancelsPromptly(t *testing.T) {
	arrived := make(chan struct{}, 1)
	server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply {
		arrived <- struct{}{}
		return testsupport.Reply{Withhold: true}
	})
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan Execution)
	go func() {
		done <- testExecutor().Execute(ctx, model.HTTPRequest{Method: "GET", URL: server.URL + "/slow"})
	}()
	<-arrived
	start := time.Now()
	cancel()
	execution := <-done
	if f := execution.Failure; f == nil || f.Category != Canceled {
		t.Fatalf("%+v", f)
	}
	if time.Since(start) > 2*time.Second {
		t.Fatal("cancellation was slow")
	}
}

func TestUntrustedCertificateFailsAsTLS(t *testing.T) {
	server := testsupport.NewTLSServer(t)
	execution := run(model.HTTPRequest{URL: server.URL + "/"})
	if f := execution.Failure; f == nil || f.Category != TLS {
		t.Fatalf("%+v %+v", f, execution.Response)
	}
	if len(server.Requests()) != 0 {
		t.Fatal("a request was sent over an untrusted connection")
	}
}

func big(size int) func(testsupport.Captured) testsupport.Reply {
	return func(testsupport.Captured) testsupport.Reply {
		return testsupport.Reply{Status: http.StatusOK, Body: []byte(strings.Repeat("a", size))}
	}
}

func TestBodyBeyondTheLimitIsTruncatedAndLabelled(t *testing.T) {
	server := testsupport.NewServer(t, big(100_000))
	e := testExecutor()
	e.MaxBodyBytes = 1024
	r := response(t, e.Execute(context.Background(), model.HTTPRequest{Method: "GET", URL: server.URL + "/big"}))
	if len(r.Body) != 1024 || r.Truncation == nil || r.Truncation.Limit != 1024 || r.Truncation.ExpectedLength == nil || *r.Truncation.ExpectedLength != 100_000 {
		t.Fatalf("%d %+v", len(r.Body), r.Truncation)
	}
}

func TestBodyWithinTheLimitIsComplete(t *testing.T) {
	server := testsupport.NewServer(t, big(1024))
	e := testExecutor()
	e.MaxBodyBytes = 1024
	r := response(t, e.Execute(context.Background(), model.HTTPRequest{Method: "GET", URL: server.URL + "/"}))
	if len(r.Body) != 1024 || r.Truncation != nil {
		t.Fatalf("%d %+v", len(r.Body), r.Truncation)
	}
}

func TestResponsesAreNeverServedFromCache(t *testing.T) {
	server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply {
		return testsupport.Text("fresh", 200, [2]string{"Cache-Control", "max-age=3600"}, [2]string{"ETag", `"v1"`})
	})
	run(model.HTTPRequest{URL: server.URL + "/cached"})
	run(model.HTTPRequest{URL: server.URL + "/cached"})
	received := server.Requests()
	if len(received) != 2 {
		t.Fatal(len(received))
	}
	for _, r := range received {
		equal(t, "If-None-Match", r.Values("If-None-Match"), nil)
		equal(t, "Cache-Control", r.Values("Cache-Control"), nil)
	}
}

func TestMetricsDescribeTheConnection(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	m := run(model.HTTPRequest{URL: server.URL + "/"}).Metrics
	if m == nil || m.Protocol != "http/1.1" || m.RemoteAddress != fmt.Sprintf("127.0.0.1:%d", server.Port) || m.TLSVersion != "" || m.TimeToFirstByte == nil {
		t.Fatalf("%+v", m)
	}
	if m.ResponseBodyBytes != 2 || m.ResponseBodyBytesDecoded != 2 || m.RequestHeaderBytes == 0 {
		t.Fatalf("sizes: %+v", m)
	}
}

func TestSameOriginRedirectIsFollowedAndRecorded(t *testing.T) {
	server := testsupport.NewServer(t, func(r testsupport.Captured) testsupport.Reply {
		if r.Target == "/start" {
			return testsupport.Redirect("/end", 302)
		}
		return testsupport.Text("done", 200)
	})
	execution := run(model.HTTPRequest{URL: server.URL + "/start", Headers: []model.KeyValue{row("Authorization", "Bearer test-token")}})
	r := response(t, execution)
	if string(r.Body) != "done" || r.URL != server.URL+"/end" || len(execution.Redirects) != 1 || execution.Redirects[0].StatusCode != 302 {
		t.Fatalf("%+v %+v", r, execution.Redirects)
	}
	for _, received := range server.Requests() {
		equal(t, "Authorization", received.Values("Authorization"), []string{"Bearer test-token"})
	}
}

func TestCrossOriginRedirectDropsCredentials(t *testing.T) {
	other := testsupport.NewServer(t, nil)
	server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply { return testsupport.Redirect(other.URL+"/landing", 302) })
	execution := run(model.HTTPRequest{URL: server.URL + "/start", Headers: []model.KeyValue{
		row("Authorization", "Bearer test-token"), row("X-Api-Key", "test-key"), row("X-Trace", "keep"),
	}})
	received := other.Requests()[0]
	equal(t, "Authorization", received.Values("Authorization"), nil)
	equal(t, "X-Api-Key", received.Values("X-Api-Key"), nil)
	equal(t, "X-Trace", received.Values("X-Trace"), []string{"keep"})
	equal(t, "removed", execution.Redirects[0].RemovedHeaders, []string{"Authorization", "X-Api-Key"})
}

func TestSeeOtherAfterPostBecomesGetWithoutBody(t *testing.T) {
	server := testsupport.NewServer(t, func(r testsupport.Captured) testsupport.Reply {
		if r.Target == "/form" {
			return testsupport.Redirect("/result", 303)
		}
		return testsupport.Text("ok", 200)
	})
	execution := run(model.HTTPRequest{Method: "POST", URL: server.URL + "/form", Body: text("a=1", "application/x-www-form-urlencoded")})
	received := server.Requests()
	if len(received) != 2 || received[0].Method != "POST" || received[1].Method != "GET" || len(received[1].Body) != 0 {
		t.Fatalf("%+v", received)
	}
	equal(t, "Content-Type", received[1].Values("Content-Type"), nil)
	if execution.Redirects[0].Method != "GET" {
		t.Fatal(execution.Redirects[0].Method)
	}
}

func TestRedirectLoopStopsAtTheLimit(t *testing.T) {
	server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply { return testsupport.Redirect("/loop", 302) })
	e := testExecutor()
	e.MaxRedirects = 3
	execution := e.Execute(context.Background(), model.HTTPRequest{Method: "GET", URL: server.URL + "/loop"})
	if response(t, execution).StatusCode != 302 || len(execution.Redirects) != 3 || len(server.Requests()) != 4 {
		t.Fatalf("%d redirects, %d requests", len(execution.Redirects), len(server.Requests()))
	}
	if !slices.ContainsFunc(execution.Warnings, func(w string) bool { return strings.Contains(w, "3 redirects") }) {
		t.Fatal(execution.Warnings)
	}
}

func TestCookiesFromResponsesAreNotReplayed(t *testing.T) {
	server := testsupport.NewServer(t, func(r testsupport.Captured) testsupport.Reply {
		if r.Target == "/login" {
			return testsupport.Redirect("/next", 302, [2]string{"Set-Cookie", "session=abc; Path=/"})
		}
		return testsupport.Text("ok", 200)
	})
	run(model.HTTPRequest{URL: server.URL + "/login"})
	received := server.Requests()
	if len(received) != 2 || received[1].Values("Cookie") != nil {
		t.Fatalf("%+v", received)
	}
}
