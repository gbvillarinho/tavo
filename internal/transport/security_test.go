package transport

import (
	"net/http"
	"net/url"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

// What the Swift app configured in its Info.plist: plain HTTP is allowed to any host, and TLS verification
// is never relaxed.

func TestPlainHTTPToANamedHostIsAllowed(t *testing.T) {
	// Reached through a loopback proxy, so there is no DNS lookup and no traffic leaves the machine.
	proxy := testsupport.NewServer(t, func(r testsupport.Captured) testsupport.Reply {
		return testsupport.Text("proxied "+r.Target, http.StatusOK)
	})
	address, err := url.Parse(proxy.URL)
	if err != nil {
		t.Fatal(err)
	}
	executor := NewExecutor()
	executor.proxy = http.ProxyURL(address)
	execution := executor.Execute(t.Context(), model.HTTPRequest{Method: "GET", URL: "http://api.tavo-ats.test/status"})
	if r := execution.Response; r == nil || r.StatusCode != 200 || string(r.Body) != "proxied http://api.tavo-ats.test/status" {
		t.Fatalf("%+v %+v", execution.Failure, execution.Response)
	}
}

func TestSelfSignedHTTPSIsStillRejected(t *testing.T) {
	server := testsupport.NewTLSServer(t)
	execution := NewExecutor().Execute(t.Context(), model.HTTPRequest{Method: "GET", URL: server.URL + "/"})
	if f := execution.Failure; f == nil || f.Category != TLS || len(server.Requests()) != 0 {
		t.Fatalf("%+v %+v", execution.Failure, execution.Response)
	}
}
