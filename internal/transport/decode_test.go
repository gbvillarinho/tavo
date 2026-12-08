package transport

import (
	"bytes"
	"compress/flate"
	"compress/gzip"
	"compress/zlib"
	"io"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

// URLSession decoded content encodings by itself; here Tavo does, keeping both sizes.
func TestCompressedResponsesAreDecodedAndBothSizesReported(t *testing.T) {
	plain := strings.Repeat("tavo ", 500)
	writers := map[string]func(io.Writer) io.WriteCloser{
		"gzip":    func(w io.Writer) io.WriteCloser { return gzip.NewWriter(w) },
		"deflate": func(w io.Writer) io.WriteCloser { return zlib.NewWriter(w) },
		"Deflate": func(w io.Writer) io.WriteCloser { f, _ := flate.NewWriter(w, flate.DefaultCompression); return f },
	}
	for encoding, writer := range writers {
		var packed bytes.Buffer
		w := writer(&packed)
		io.WriteString(w, plain)
		w.Close()
		server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply {
			return testsupport.Reply{Status: 200, Headers: [][2]string{{"Content-Encoding", encoding}}, Body: packed.Bytes()}
		})
		execution := run(model.HTTPRequest{URL: server.URL})
		if r := response(t, execution); string(r.Body) != plain {
			t.Fatalf("%s: %d bytes", encoding, len(r.Body))
		}
		m := execution.Metrics
		if m.ResponseBodyBytes != int64(packed.Len()) || m.ResponseBodyBytesDecoded != int64(len(plain)) {
			t.Fatalf("%s: wire %d, decoded %d", encoding, m.ResponseBodyBytes, m.ResponseBodyBytesDecoded)
		}
		// The limit applies to decoded bytes.
		e := testExecutor()
		e.MaxBodyBytes = 100
		r := response(t, e.Execute(t.Context(), model.HTTPRequest{Method: "GET", URL: server.URL}))
		if len(r.Body) != 100 || r.Truncation == nil {
			t.Fatalf("%s: %d %+v", encoding, len(r.Body), r.Truncation)
		}
		// HEAD announces the encoding and has no body.
		if r := response(t, run(model.HTTPRequest{Method: "HEAD", URL: server.URL})); len(r.Body) != 0 {
			t.Fatalf("%s: HEAD body %d", encoding, len(r.Body))
		}
	}
}

func TestCorruptCompressedBodyIsAProtocolFailure(t *testing.T) {
	server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply {
		return testsupport.Reply{Status: 200, Headers: [][2]string{{"Content-Encoding", "gzip"}}, Body: []byte("not gzip at all")}
	})
	if f := run(model.HTTPRequest{URL: server.URL}).Failure; f == nil || f.Category != Protocol {
		t.Fatalf("%+v", f)
	}
}
