package transport

import (
	"bufio"
	"compress/flate"
	"compress/gzip"
	"compress/zlib"
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptrace"
	"net/url"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/egoist/mygo/netproxy"
	"github.com/gbvillarinho/tavo/internal/model"
)

// Executor sends requests. Each call uses its own http.Transport, so connections, cookies and
// credentials never carry over between executions, and nothing is cached.
type Executor struct {
	// IdleTimeout is the longest wait for the next bytes, including connection setup.
	IdleTimeout time.Duration
	// TotalTimeout is the longest time for the whole exchange.
	TotalTimeout time.Duration
	// MaxBodyBytes is how much of a response is kept; reading stops there.
	MaxBodyBytes int
	MaxRedirects int
	UserAgent    string
	// roots replaces the system's trusted certificates in tests; verification is never turned off.
	roots *x509.CertPool
	// proxy replaces the system's proxy settings in tests.
	proxy func(*http.Request) (*url.URL, error)
}

// NewExecutor has Tavo's limits.
func NewExecutor() Executor {
	return Executor{
		IdleTimeout: 30 * time.Second, TotalTimeout: time.Minute, MaxBodyBytes: 32 << 20, MaxRedirects: 10,
		UserAgent: "Tavo/" + model.Version,
	}
}

var errTimedOut = errors.New("timed out")

// Execute sends a snapshot of request. It never fails: every outcome, including cancellation of ctx,
// is reported in the returned execution.
func (e Executor) Execute(ctx context.Context, request model.HTTPRequest) Execution {
	start := time.Now()
	result := Execution{
		ID: model.NewID(), Request: request, StartedAt: start,
		Warnings: []string{}, ConfiguredHeaders: []HeaderField{}, Redirects: []Redirect{},
	}
	p, err := prepare(request, e.UserAgent)
	if err != nil {
		result.Failure = failure(InvalidConfiguration, err.Error())
		result.Duration = time.Since(start)
		return result
	}
	result.Warnings = append(result.Warnings, p.warnings...)
	result.URL = p.url.String()
	result.ConfiguredHeaders = sortedHeaders(p.headers)

	run, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	total := time.AfterFunc(e.TotalTimeout, func() { cancel(errTimedOut) })
	defer total.Stop()
	idle := time.AfterFunc(e.IdleTimeout, func() { cancel(errTimedOut) })
	defer idle.Stop()

	roundTripper := &http.Transport{
		// The system's proxy settings (with PAC files), unless the environment names one.
		Proxy: netproxy.Proxy,
		// Tavo decodes responses itself, to report both sizes.
		DisableCompression:    true,
		ForceAttemptHTTP2:     true,
		ExpectContinueTimeout: time.Second,
	}
	if e.proxy != nil {
		roundTripper.Proxy = e.proxy
	}
	if e.roots != nil {
		roundTripper.TLSClientConfig = &tls.Config{RootCAs: e.roots}
	}
	defer roundTripper.CloseIdleConnections()

	exchange := &exchange{executor: e, progress: func() { idle.Reset(e.IdleTimeout) }}
	exchange.run(run, roundTripper, p, &result)
	if f := result.Failure; f != nil && f.Category != InvalidConfiguration {
		// A timeout or cancellation surfaces as whatever operation it interrupted.
		switch {
		case errors.Is(context.Cause(run), errTimedOut):
			result.Failure = failure(Timeout, fmt.Sprintf("No data arrived for %d s, or the request took longer than %d s.",
				int(e.IdleTimeout.Seconds()), int(e.TotalTimeout.Seconds())))
		case ctx.Err() != nil:
			result.Failure = failure(Canceled, "The request was canceled.")
		}
	}
	result.Metrics = exchange.metrics()
	result.Duration = time.Since(start)
	return result
}

// exchange is one execution's hops.
type exchange struct {
	executor Executor
	progress func()
	trace    *recorder
	response *http.Response
	wire     *countingReader
	decoded  int64
	ended    time.Time
}

func (x *exchange) run(ctx context.Context, roundTripper http.RoundTripper, p prepared, result *Execution) {
	current := p
	for {
		x.trace = &recorder{progress: x.progress}
		x.response = nil
		request := newRequest(httptrace.WithClientTrace(ctx, x.trace.clientTrace()), current)
		x.trace.requestLine = int64(len(current.method) + len(current.url.RequestURI()) + len(" HTTP/1.1\r\n") + 1)
		x.trace.bodyBytes = int64(len(current.body))
		response, err := roundTripper.RoundTrip(request)
		if err != nil {
			result.Failure = classify(err, x.trace.handshakeFailed(), current.url)
			return
		}
		x.progress()
		x.response = response
		location := response.Header.Get("Location")
		if !isRedirect(response.StatusCode) || location == "" {
			x.read(response, current.url, result)
			return
		}
		if len(result.Redirects) >= x.executor.MaxRedirects {
			result.Warnings = append(result.Warnings, fmt.Sprintf("Stopped after %d redirects; the last redirect response is shown.", x.executor.MaxRedirects))
			x.read(response, current.url, result)
			return
		}
		next, hop, err := follow(p, current, response.StatusCode, location)
		io.Copy(io.Discard, io.LimitReader(response.Body, 64<<10))
		response.Body.Close()
		if err != nil {
			result.Failure = failure(Protocol, "The server redirected to a location Tavo can't request. "+err.Error())
			return
		}
		result.Redirects = append(result.Redirects, hop)
		current = next
	}
}

func newRequest(ctx context.Context, p prepared) *http.Request {
	request := &http.Request{
		Method: p.method, URL: p.url, Host: p.url.Host, Header: http.Header{},
		Proto: "HTTP/1.1", ProtoMajor: 1, ProtoMinor: 1,
	}
	for _, h := range p.headers {
		switch canonical := http.CanonicalHeaderKey(h.Name); canonical {
		case "Host":
			request.Host = h.Value
		case "Content-Length", "Transfer-Encoding", "Trailer":
			// The transport frames the body itself.
		case "User-Agent", "Accept", "Accept-Encoding", "Connection", "Content-Type", "Expect", "Range":
			// net/http looks these up by their canonical names.
			request.Header[canonical] = append(request.Header[canonical], h.Value)
		default:
			request.Header[h.Name] = append(request.Header[h.Name], h.Value)
		}
	}
	if _, ok := lookup(p.headers, "Accept"); !ok {
		request.Header.Set("Accept", "*/*")
	}
	if _, ok := lookup(p.headers, "Accept-Encoding"); !ok {
		request.Header.Set("Accept-Encoding", "gzip, deflate")
	}
	if p.body != "" {
		request.ContentLength = int64(len(p.body))
		request.GetBody = func() (io.ReadCloser, error) { return io.NopCloser(strings.NewReader(p.body)), nil }
		request.Body, _ = request.GetBody()
	}
	return request.WithContext(ctx)
}

func isRedirect(status int) bool {
	switch status {
	case 301, 302, 303, 307, 308:
		return true
	}
	return false
}

// follow builds the next hop from the original request: 303 (and 301 or 302 after a POST) becomes a GET
// without a body, as browsers and URLSession do. Credentials stay on the original origin and never
// follow a redirect to another one.
func follow(original, current prepared, status int, location string) (prepared, Redirect, error) {
	target, err := current.url.Parse(location)
	if err != nil {
		return prepared{}, Redirect{}, err
	}
	if target.Scheme = strings.ToLower(target.Scheme); target.Scheme != "http" && target.Scheme != "https" || target.Host == "" {
		return prepared{}, Redirect{}, fmt.Errorf("%q is not an http or https URL.", location)
	}
	target.Fragment, target.RawFragment, target.User = "", "", nil
	next := prepared{method: current.method, url: target, body: current.body}
	if status == 303 && current.method != "HEAD" || (status == 301 || status == 302) && current.method == "POST" {
		next.method, next.body = "GET", ""
	}
	sameOrigin := origin(target) == origin(original.url)
	droppedBody := original.body != "" && next.body == ""
	removed := []string{}
	for _, h := range original.headers {
		lower := strings.ToLower(h.Name)
		switch {
		case droppedBody && strings.HasPrefix(lower, "content-"):
		case !sameOrigin && model.IsSensitiveName(h.Name):
			if !slices.Contains(removed, h.Name) {
				removed = append(removed, h.Name)
			}
		case !sameOrigin && lower == "host":
		default:
			next.headers = append(next.headers, h)
		}
	}
	slices.Sort(removed)
	return next, Redirect{StatusCode: status, From: current.url.String(), To: target.String(), Method: next.method, RemovedHeaders: removed}, nil
}

func origin(u *url.URL) string {
	port := u.Port()
	if port == "" {
		port = "80"
		if u.Scheme == "https" {
			port = "443"
		}
	}
	return u.Scheme + "://" + strings.ToLower(u.Hostname()) + ":" + port
}

type countingReader struct {
	reader   io.Reader
	progress func()
	count    int64
	err      error
}

func (r *countingReader) Read(p []byte) (int, error) {
	n, err := r.reader.Read(p)
	r.count += int64(n)
	if n > 0 {
		r.progress()
	}
	if err != nil && err != io.EOF {
		r.err = err
	}
	return n, err
}

func decoder(encoding string, source *bufio.Reader) (io.Reader, string, error) {
	switch encoding {
	case "", "identity":
		return source, "", nil
	case "gzip", "x-gzip":
		r, err := gzip.NewReader(source)
		return r, "", err
	case "deflate":
		// Servers send both zlib-wrapped and raw deflate under this name.
		if head, err := source.Peek(2); err == nil && head[0]&0x0f == 8 && (int(head[0])<<8|int(head[1]))%31 == 0 {
			r, err := zlib.NewReader(source)
			return r, "", err
		}
		return flate.NewReader(source), "", nil
	}
	return source, fmt.Sprintf("Tavo can't decode the “%s” content encoding; the body is shown as received.", encoding), nil
}

func (x *exchange) read(response *http.Response, target *url.URL, result *Execution) {
	defer response.Body.Close()
	limit := x.executor.MaxBodyBytes
	x.wire = &countingReader{reader: response.Body, progress: x.progress}
	body := []byte{}
	source := bufio.NewReader(x.wire)
	// A response without a body (HEAD, 204) may still name an encoding.
	if response.StatusCode != http.StatusSwitchingProtocols {
		if _, err := source.Peek(1); err == nil {
			reader, warning, err := decoder(strings.ToLower(strings.TrimSpace(response.Header.Get("Content-Encoding"))), source)
			if warning != "" {
				result.Warnings = append(result.Warnings, warning)
			}
			if err == nil {
				body, err = io.ReadAll(io.LimitReader(reader, int64(limit)+1))
			}
			if err != nil {
				x.fail(err, target, result)
				return
			}
		} else if err != io.EOF {
			x.fail(err, target, result)
			return
		}
	}
	x.ended = time.Now()
	var truncation *Truncation
	if len(body) > limit {
		body = body[:limit]
		truncation = &Truncation{Limit: limit}
		if length := response.ContentLength; length >= 0 {
			truncation.ExpectedLength = &length
		}
	}
	x.decoded = int64(len(body))

	headers := []HeaderField{}
	for name, values := range response.Header {
		for _, v := range values {
			headers = append(headers, HeaderField{name, v})
		}
	}
	result.Response = &Response{
		StatusCode: response.StatusCode, Reason: reasonPhrases[response.StatusCode], Headers: sortedHeaders(headers),
		Body: body, Truncation: truncation, URL: target.String(),
	}
}

// fail reports a body that could not be read: a broken connection, or content that doesn't decode.
func (x *exchange) fail(err error, target *url.URL, result *Execution) {
	if x.wire.err != nil {
		result.Failure = failure(Connection, fmt.Sprintf("The connection to %s was lost while receiving the response. %v", target.Host, x.wire.err))
		return
	}
	result.Failure = failure(Protocol, "The response body could not be decoded. "+err.Error())
}

func sortedHeaders(headers []HeaderField) []HeaderField {
	out := append([]HeaderField{}, headers...)
	slices.SortStableFunc(out, func(a, b HeaderField) int {
		return strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name))
	})
	return out
}

// classify explains a transport error and what the user can do about it.
func classify(err error, handshakeFailed bool, target *url.URL) *Failure {
	var dnsError *net.DNSError
	var certificate *tls.CertificateVerificationError
	var record tls.RecordHeaderError
	var alert tls.AlertError
	var opError *net.OpError
	text := err.Error()
	explain := func(category Category, advice string) *Failure { return failure(category, advice+" "+text) }
	switch {
	case errors.As(err, &dnsError):
		return explain(DNS, fmt.Sprintf("Check the host name “%s” and your network or VPN.", target.Hostname()))
	case errors.As(err, &opError) && opError.Op == "proxyconnect":
		return explain(Connection, "The proxy set for this computer could not be reached.")
	case handshakeFailed, errors.As(err, &certificate), errors.As(err, &record), errors.As(err, &alert),
		strings.Contains(text, "HTTP response to HTTPS client"):
		return explain(TLS, fmt.Sprintf("The TLS connection to %s could not be established or its certificate is not trusted. Certificate verification stays on.", target.Host))
	case strings.Contains(text, "malformed"):
		return explain(Protocol, "The server's response was not valid HTTP.")
	case errors.As(err, &opError), errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF),
		errors.Is(err, syscall.ECONNRESET), errors.Is(err, syscall.EPIPE), strings.Contains(text, "server closed"):
		return explain(Connection, fmt.Sprintf("Check that a server is running and reachable at %s.", target.Host))
	}
	return failure(Other, text)
}

// recorder collects httptrace events of one hop. Events arrive on the transport's goroutines.
type recorder struct {
	progress func()

	mu                        sync.Mutex
	dnsStart, dnsDone         time.Time
	connectStart, connectDone time.Time
	tlsStart, tlsDone         time.Time
	gotConn, firstByte        time.Time
	tlsError                  error
	remote                    string
	reused                    bool
	sent                      []HeaderField
	requestLine, bodyBytes    int64
}

func (r *recorder) at(t *time.Time) {
	r.mu.Lock()
	*t = time.Now()
	r.mu.Unlock()
	r.progress()
}

func (r *recorder) clientTrace() *httptrace.ClientTrace {
	return &httptrace.ClientTrace{
		DNSStart:          func(httptrace.DNSStartInfo) { r.at(&r.dnsStart) },
		DNSDone:           func(httptrace.DNSDoneInfo) { r.at(&r.dnsDone) },
		ConnectStart:      func(string, string) { r.at(&r.connectStart) },
		ConnectDone:       func(string, string, error) { r.at(&r.connectDone) },
		TLSHandshakeStart: func() { r.at(&r.tlsStart) },
		TLSHandshakeDone: func(_ tls.ConnectionState, err error) {
			r.mu.Lock()
			r.tlsError = err
			r.mu.Unlock()
			r.at(&r.tlsDone)
		},
		GotConn: func(info httptrace.GotConnInfo) {
			r.mu.Lock()
			r.remote, r.reused = info.Conn.RemoteAddr().String(), info.Reused
			r.mu.Unlock()
			r.at(&r.gotConn)
		},
		GotFirstResponseByte: func() { r.at(&r.firstByte) },
		WroteHeaderField: func(name string, values []string) {
			// HTTP/2 pseudo-headers: only the authority is a field a user would recognize.
			if name == ":authority" {
				name = "Host"
			} else if strings.HasPrefix(name, ":") {
				return
			}
			r.mu.Lock()
			defer r.mu.Unlock()
			for _, v := range values {
				r.sent = append(r.sent, HeaderField{name, v})
			}
		},
		WroteRequest: func(httptrace.WroteRequestInfo) { r.progress() },
	}
}

func (r *recorder) handshakeFailed() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.tlsError != nil
}

func span(start, end time.Time) *time.Duration {
	if start.IsZero() || end.IsZero() {
		return nil
	}
	d := end.Sub(start)
	return &d
}

// metrics describes the last hop, or nil when no connection was attempted.
func (x *exchange) metrics() *Metrics {
	r := x.trace
	if r == nil {
		return nil
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	m := &Metrics{
		SentHeaders: sortedHeaders(r.sent), RemoteAddress: r.remote, ReusedConnection: r.reused,
		DNSLookup: span(r.dnsStart, r.dnsDone), Connect: span(r.connectStart, r.connectDone),
		TLSHandshake: span(r.tlsStart, r.tlsDone), TimeToFirstByte: span(r.gotConn, r.firstByte),
		Download: span(r.firstByte, x.ended),
	}
	if len(r.sent) > 0 {
		m.RequestHeaderBytes, m.RequestBodyBytes = r.requestLine+2, r.bodyBytes
		for _, h := range r.sent {
			m.RequestHeaderBytes += int64(len(h.Name) + len(h.Value) + 4)
		}
	}
	if response := x.response; response != nil {
		switch response.ProtoMajor {
		case 2:
			m.Protocol = "h2"
		default:
			m.Protocol = strings.ToLower(response.Proto)
		}
		if response.TLS != nil {
			m.TLSVersion = tls.VersionName(response.TLS.Version)
		}
		m.ResponseHeaderBytes = int64(len(response.Proto) + len(response.Status) + 5)
		for name, values := range response.Header {
			for _, v := range values {
				m.ResponseHeaderBytes += int64(len(name) + len(v) + 4)
			}
		}
	}
	if x.wire != nil {
		m.ResponseBodyBytes, m.ResponseBodyBytesDecoded = x.wire.count, x.decoded
	}
	return m
}
