package transport

import (
	"crypto/x509"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
)

// Most real APIs speak HTTP/2: custom header casing, a Host override, a body and a redirect must work
// there too, and the report must say what happened.
func TestHTTP2OverTLS(t *testing.T) {
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/start" {
			http.Redirect(w, r, "/end", http.StatusTemporaryRedirect)
			return
		}
		body, _ := io.ReadAll(r.Body)
		w.Header().Set("X-Seen", strings.Join([]string{r.Proto, r.Header.Get("X-Custom"), r.Header.Get("Authorization"), string(body)}, "|"))
	}))
	server.EnableHTTP2 = true
	server.StartTLS()
	defer server.Close()

	e := testExecutor()
	e.roots = x509.NewCertPool()
	e.roots.AddCert(server.Certificate())
	execution := e.Execute(t.Context(), model.HTTPRequest{
		Method: "POST", URL: server.URL + "/start",
		Headers: []model.KeyValue{row("x-CUSTOM", "one"), row("authorization", "Bearer t")},
		Body:    text("hello", "text/plain"),
	})
	r := response(t, execution)
	if got := header(r, "X-Seen"); got != "HTTP/2.0|one|Bearer t|hello" {
		t.Fatal(got)
	}
	m := execution.Metrics
	if m.Protocol != "h2" || m.TLSVersion != "TLS 1.3" || len(m.SentHeaders) == 0 || len(execution.Redirects) != 1 {
		t.Fatalf("%+v %+v", m, execution.Redirects)
	}
}
