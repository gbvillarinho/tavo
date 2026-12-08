// Package testsupport holds helpers shared by tests: a local server that records what clients send.
package testsupport

import (
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
)

// Captured is a request as the server received it over TCP. Header includes Host.
type Captured struct {
	Method string
	// Target is the request-target exactly as sent (/path?query).
	Target           string
	Header           http.Header
	TransferEncoding []string
	Body             []byte
}

// Values returns every value of a header, in order.
func (c Captured) Values(name string) []string { return c.Header[http.CanonicalHeaderKey(name)] }

// Names returns the header names received, lowercased and sorted.
func (c Captured) Names() []string {
	var names []string
	for name := range c.Header {
		names = append(names, strings.ToLower(name))
	}
	slices.Sort(names)
	return names
}

// Reply is what the server answers. Withhold accepts the request and never answers.
type Reply struct {
	Status   int
	Headers  [][2]string
	Body     []byte
	Withhold bool
}

// Text is a plain-text reply.
func Text(text string, status int, headers ...[2]string) Reply {
	return Reply{Status: status, Headers: append([][2]string{{"Content-Type", "text/plain; charset=utf-8"}}, headers...), Body: []byte(text)}
}

// Redirect answers with a Location header.
func Redirect(location string, status int, headers ...[2]string) Reply {
	return Reply{Status: status, Headers: append([][2]string{{"Location", location}}, headers...)}
}

// Server records the requests it receives.
type Server struct {
	URL      string
	Port     int
	mu       sync.Mutex
	requests []Captured
}

// Requests returns what has arrived so far.
func (s *Server) Requests() []Captured {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.requests)
}

// NewServer starts a server on 127.0.0.1 for the test. A nil handler answers 200 "ok".
func NewServer(t testing.TB, handler func(Captured) Reply) *Server {
	t.Helper()
	return start(t, handler, false)
}

// NewTLSServer serves HTTPS with a synthetic self-signed certificate no client trusts.
func NewTLSServer(t testing.TB) *Server {
	t.Helper()
	return start(t, nil, true)
}

func start(t testing.TB, handler func(Captured) Reply, tls bool) *Server {
	if handler == nil {
		handler = func(Captured) Reply { return Text("ok", http.StatusOK) }
	}
	s := &Server{}
	closing := make(chan struct{})
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			return
		}
		captured := Captured{Method: r.Method, Target: r.RequestURI, Header: r.Header.Clone(), TransferEncoding: r.TransferEncoding, Body: body}
		captured.Header["Host"] = []string{r.Host}
		s.mu.Lock()
		s.requests = append(s.requests, captured)
		s.mu.Unlock()
		reply := handler(captured)
		if reply.Withhold {
			select {
			case <-r.Context().Done():
			case <-closing:
			}
			return
		}
		// Only the headers the test asked for: no sniffed Content-Type.
		w.Header()["Content-Type"] = nil
		for _, h := range reply.Headers {
			if http.CanonicalHeaderKey(h[0]) == "Content-Type" {
				w.Header().Del("Content-Type")
			}
			w.Header().Add(h[0], h[1])
		}
		if r.Method != http.MethodHead && reply.Status != http.StatusNoContent && reply.Status != http.StatusNotModified {
			w.Header().Set("Content-Length", strconv.Itoa(len(reply.Body)))
		}
		w.WriteHeader(reply.Status)
		w.Write(reply.Body)
	}))
	server.Config.ErrorLog = log.New(io.Discard, "", 0)
	if tls {
		server.StartTLS()
	} else {
		server.Start()
	}
	t.Cleanup(func() {
		close(closing)
		server.Close()
	})
	s.URL = server.URL
	s.Port = server.Listener.Addr().(*net.TCPAddr).Port
	return s
}

// UnusedPort is a port on 127.0.0.1 that nothing listens on.
func UnusedPort(t testing.TB) int {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := listener.Addr().(*net.TCPAddr).Port
	listener.Close()
	return port
}
