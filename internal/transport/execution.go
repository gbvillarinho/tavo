// Package transport sends HTTP requests with net/http, and writes them as commands. The app and the
// CLI use it unchanged.
package transport

import (
	"time"

	"github.com/gbvillarinho/tavo/internal/model"
)

// HeaderField is one header line.
type HeaderField struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

// Execution is the record of one Send: the request snapshot and what happened to it. Exactly one of
// Response and Failure is set.
type Execution struct {
	ID model.ID `json:"id"`
	// Request is the request exactly as it was when Send was pressed.
	Request   model.HTTPRequest `json:"request"`
	StartedAt time.Time         `json:"startedAt"`
	Duration  time.Duration     `json:"duration"`
	Response  *Response         `json:"response"`
	Failure   *Failure          `json:"failure"`
	// Warnings are differences between the configured request and what was sent or shown.
	Warnings []string `json:"warnings"`
	// URL and ConfiguredHeaders are what Tavo asked to send.
	URL               string        `json:"url"`
	ConfiguredHeaders []HeaderField `json:"configuredHeaders"`
	Redirects         []Redirect    `json:"redirects"`
	// Metrics is nil when nothing was sent.
	Metrics *Metrics `json:"metrics"`
}

// Response is what the server answered.
type Response struct {
	StatusCode int `json:"statusCode"`
	// Reason is the registered phrase for the status code, or "".
	Reason string `json:"reason"`
	// Headers are sorted by name; repeated fields stay separate, in the order received.
	Headers []HeaderField `json:"headers"`
	// Body is decoded (gzip and deflate removed).
	Body []byte `json:"body"`
	// Truncation is set when reading stopped at the size limit; Body is then only the beginning.
	Truncation *Truncation `json:"truncation"`
	URL        string      `json:"url"`
}

type Truncation struct {
	Limit int `json:"limit"`
	// ExpectedLength is what the server announced, or nil.
	ExpectedLength *int64 `json:"expectedLength"`
}

type Redirect struct {
	StatusCode int    `json:"statusCode"`
	From       string `json:"from"`
	To         string `json:"to"`
	// Method is the one used for the next hop.
	Method string `json:"method"`
	// RemovedHeaders are credential headers dropped because the next hop is another origin.
	RemovedHeaders []string `json:"removedHeaders"`
}

// Category classifies a failure.
type Category string

const (
	DNS                  Category = "dns"
	Connection           Category = "connection"
	TLS                  Category = "tls"
	Timeout              Category = "timeout"
	Canceled             Category = "canceled"
	InvalidConfiguration Category = "invalidConfiguration"
	Protocol             Category = "protocol"
	Other                Category = "other"
)

// Failure is why there is no response.
type Failure struct {
	Category Category `json:"category"`
	Title    string   `json:"title"`
	Message  string   `json:"message"`
}

var titles = map[Category]string{
	DNS: "Host not found", Connection: "Connection failed", TLS: "Secure connection failed", Timeout: "Timed out",
	Canceled: "Canceled", InvalidConfiguration: "Request can't be sent", Protocol: "Invalid response", Other: "Request failed",
}

func failure(category Category, message string) *Failure {
	return &Failure{category, titles[category], message}
}

// Metrics are measurements of the last exchange. A nil duration means unavailable, not zero.
type Metrics struct {
	// SentHeaders are the request header lines as written to the connection.
	SentHeaders         []HeaderField  `json:"sentHeaders"`
	Protocol            string         `json:"protocol"`
	RemoteAddress       string         `json:"remoteAddress"`
	TLSVersion          string         `json:"tlsVersion"`
	ReusedConnection    bool           `json:"reusedConnection"`
	DNSLookup           *time.Duration `json:"dnsLookup"`
	Connect             *time.Duration `json:"connect"`
	TLSHandshake        *time.Duration `json:"tlsHandshake"`
	TimeToFirstByte     *time.Duration `json:"timeToFirstByte"`
	Download            *time.Duration `json:"download"`
	RequestHeaderBytes  int64          `json:"requestHeaderBytes"`
	RequestBodyBytes    int64          `json:"requestBodyBytes"`
	ResponseHeaderBytes int64          `json:"responseHeaderBytes"`
	// ResponseBodyBytes counts the body as transferred, before content decoding.
	ResponseBodyBytes        int64 `json:"responseBodyBytes"`
	ResponseBodyBytesDecoded int64 `json:"responseBodyBytesDecoded"`
}

// IANA HTTP Status Code Registry (RFC 9110 and the RFCs it references).
var reasonPhrases = map[int]string{
	100: "Continue", 101: "Switching Protocols", 102: "Processing", 103: "Early Hints",
	200: "OK", 201: "Created", 202: "Accepted", 203: "Non-Authoritative Information", 204: "No Content",
	205: "Reset Content", 206: "Partial Content", 207: "Multi-Status", 208: "Already Reported", 226: "IM Used",
	300: "Multiple Choices", 301: "Moved Permanently", 302: "Found", 303: "See Other", 304: "Not Modified",
	305: "Use Proxy", 307: "Temporary Redirect", 308: "Permanent Redirect",
	400: "Bad Request", 401: "Unauthorized", 402: "Payment Required", 403: "Forbidden", 404: "Not Found",
	405: "Method Not Allowed", 406: "Not Acceptable", 407: "Proxy Authentication Required", 408: "Request Timeout",
	409: "Conflict", 410: "Gone", 411: "Length Required", 412: "Precondition Failed", 413: "Content Too Large",
	414: "URI Too Long", 415: "Unsupported Media Type", 416: "Range Not Satisfiable", 417: "Expectation Failed",
	421: "Misdirected Request", 422: "Unprocessable Content", 423: "Locked", 424: "Failed Dependency",
	425: "Too Early", 426: "Upgrade Required", 428: "Precondition Required", 429: "Too Many Requests",
	431: "Request Header Fields Too Large", 451: "Unavailable For Legal Reasons",
	500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable",
	504: "Gateway Timeout", 505: "HTTP Version Not Supported", 506: "Variant Also Negotiates",
	507: "Insufficient Storage", 508: "Loop Detected", 511: "Network Authentication Required",
}
