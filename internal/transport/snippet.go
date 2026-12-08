package transport

import (
	"errors"
	"fmt"
	"strings"
	"unicode"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/template"
)

// SnippetFormat is a command-line tool a request can be written for.
type SnippetFormat string

const (
	Curl   SnippetFormat = "curl"
	HTTPie SnippetFormat = "httpie"
)

// CurlCommand is a cURL command for one request, with what it can't reproduce of Tavo's behavior.
type CurlCommand struct {
	Text  string   `json:"text"`
	Notes []string `json:"notes"`
}

// curlPreamble starts every command. -q must come first: it stops curl reading the user's .curlrc, which
// could add options to a shared command. --globoff keeps {} and [] (as in {{name}}) literal. Only http
// and https are allowed, also after redirects, which are followed as Tavo follows them (at most 10).
const curlPreamble = "curl -q --globoff --proto '=http,https' --proto-redir '=http,https' --location --max-redirs 10"

const timeoutNote = "Tavo's timeout limits the time without data; curl has no exact equivalent, so the command sets none."

// NewCurlCommand writes the request as a cURL command for POSIX sh, bash and zsh, validated as Tavo
// validates a request before sending: a token method, valid header names, no line breaks or NUL in
// values and one value for single-value headers. {{name}} references are kept visible for the reader to
// substitute; with references in the URL or query the URL is written as typed with the query rows
// encoded around them. Every argument is one single-quoted shell word. The command is never run.
func NewCurlCommand(r model.HTTPRequest) (CurlCommand, error) {
	if !isToken(r.Method) {
		return CurlCommand{}, fmt.Errorf("“%s” is not a valid HTTP method name.", r.Method)
	}
	target, err := curlURL(r)
	if err != nil {
		return CurlCommand{}, err
	}
	groups, err := headerGroups(r.Headers)
	if err != nil {
		return CurlCommand{}, err
	}
	var headers []HeaderField
	for _, g := range groups {
		lower := strings.ToLower(g.name)
		if len(g.values) > 1 && singletonFields[lower] {
			return CurlCommand{}, fmt.Errorf("“%s” is set %d times, but HTTP allows only one value. Disable all but one.", g.name, len(g.values))
		}
		if lower == "cookie" {
			g.values = []string{strings.Join(g.values, "; ")}
		}
		for _, v := range g.values {
			headers = append(headers, HeaderField{g.name, v})
		}
	}
	body := bodyText(r)
	if body != "" {
		if strings.EqualFold(r.Method, "HEAD") {
			return CurlCommand{}, errors.New("curl can't send a body with HEAD. Remove the body or use another method.")
		}
		if strings.ContainsRune(body, 0) {
			return CurlCommand{}, errors.New("The body contains a NUL character, which a command-line argument can't hold.")
		}
		if _, ok := lookup(headers, "Content-Type"); !ok && r.Body.ContentType != "" {
			headers = append(headers, HeaderField{"Content-Type", r.Body.ContentType})
		}
	}
	notes := []string{timeoutNote}
	if !strings.EqualFold(r.Method, "HEAD") && !curlInfersMethod(r.Method, body != "") {
		notes = append(notes, "curl keeps the method set with -X on every redirect; Tavo switches to GET after a 303.")
	}
	return CurlCommand{formatCurl(r.Method, target, headers, body), notes}, nil
}

func bodyText(r model.HTTPRequest) string {
	if r.Body.Type == model.BodyText {
		return r.Body.Text
	}
	return ""
}

// curlURL is the URL as sent; with references in the URL or query, as typed with the query rows encoded
// around them.
func curlURL(r model.HTTPRequest) (string, error) {
	hasReferences := template.ContainsSyntax(r.URL)
	for _, row := range queryRows(r.Query) {
		hasReferences = hasReferences || template.ContainsSyntax(row.Name) || template.ContainsSyntax(row.Value)
	}
	var result string
	if hasReferences {
		base := strings.TrimSpace(r.URL)
		if base == "" {
			return "", errors.New("Enter a URL.")
		}
		head, _, _ := strings.Cut(base, "#")
		var items []string
		for _, row := range queryRows(r.Query) {
			items = append(items, encodeKeepingReferences(row.Name, true)+"="+encodeKeepingReferences(row.Value, false))
		}
		result = appendQuery(head, items)
	} else {
		u, err := EffectiveURL(r)
		if err != nil {
			return "", err
		}
		result = u.String()
	}
	if strings.ContainsFunc(result, unicode.IsControl) {
		return "", errors.New("The URL contains a line break or another control character.")
	}
	return result, nil
}

func appendQuery(base string, items []string) string {
	if len(items) == 0 {
		return base
	}
	separator := "?"
	if strings.Contains(base, "?") {
		separator = "&"
	}
	return base + separator + strings.Join(items, "&")
}

// encodeKeepingReferences percent-encodes literal text as Tavo sends it and leaves references as written.
func encodeKeepingReferences(text string, isName bool) string {
	var b strings.Builder
	for _, part := range template.Parse(text) {
		switch part.Kind {
		case template.Text:
			b.WriteString(model.EncodeQueryComponent(part.Value, isName))
		case template.Variable:
			b.WriteString("{{" + part.Value + "}}")
		case template.Dynamic:
			b.WriteString("{{$" + part.Value + "}}")
		}
	}
	return b.String()
}

// curl sends GET without a body and POST with --data-raw by itself. An explicit -X would also force the
// method on every redirect, where Tavo, like browsers, switches to GET after a 303.
func curlInfersMethod(method string, hasBody bool) bool {
	return method == "GET" && !hasBody || method == "POST" && hasBody
}

func formatCurl(method, target string, headers []HeaderField, body string) string {
	request := ""
	switch {
	case strings.EqualFold(method, "HEAD"):
		// HEAD needs --head: with -X HEAD, curl waits for a body that never comes.
		request = "--head "
	case !curlInfersMethod(method, body != ""):
		request = "-X " + shellQuoteIfNeeded(method) + " "
	}
	lines := []string{curlPreamble, request + "--url " + ShellQuote(target)}
	for _, h := range headers {
		value := h.Name + ": " + h.Value
		if h.Value == "" {
			value = h.Name + ";"
		}
		lines = append(lines, "-H "+ShellQuote(value))
	}
	// --data-raw, not --data: a body starting with @ would make curl read a file.
	if body != "" {
		lines = append(lines, "--data-raw "+ShellQuote(body))
	}
	return strings.Join(lines, " \\\n  ")
}

// Snippet is a shell command (POSIX sh, bash, zsh) that sends this request as Tavo would. For cURL this
// is NewCurlCommand; a draft Tavo couldn't send yet is still written, row by row, so it can be fixed
// elsewhere. Variables should already be resolved; references left in the request are written as they
// are. The tools' own headers (User-Agent, Accept) are left to them.
func Snippet(r model.HTTPRequest, format SnippetFormat) string {
	body := bodyText(r)
	if format == Curl {
		if command, err := NewCurlCommand(r); err == nil {
			return command.Text
		}
		return formatCurl(r.Method, snippetURL(r), snippetHeaders(r), body)
	}
	lines := []string{"http " + shellQuoteIfNeeded(r.Method) + " " + ShellQuote(snippetURL(r))}
	// "Name:value"; an empty value is "Name;" (a bare "Name:" removes the header).
	for _, h := range snippetHeaders(r) {
		item := h.Name + ";"
		if h.Value != "" {
			item = h.Name + ":" + escapeHTTPieValue(h.Value)
		}
		lines = append(lines, ShellQuote(item))
	}
	// --raw sends the body exactly as written. Last, like curl's --data-raw, so the request line and
	// headers read first; HTTPie's argument parser takes options after the request items.
	if body != "" {
		lines = append(lines, "--raw "+ShellQuote(body))
	}
	return strings.Join(lines, " \\\n  ")
}

// snippetURL is the URL as sent, or, when it can't be sent yet (no scheme, unresolved host), as written
// with the query appended.
func snippetURL(r model.HTTPRequest) string {
	if u, err := EffectiveURL(r); err == nil {
		return u.String()
	}
	return appendQuery(strings.TrimSpace(r.URL), encodedRows(r.Query))
}

// snippetHeaders are the enabled, named rows in order, plus the body's content type when no header sets one.
func snippetHeaders(r model.HTTPRequest) []HeaderField {
	var headers []HeaderField
	for _, row := range r.Headers {
		if row.Enabled && row.Name != "" {
			headers = append(headers, HeaderField{row.Name, row.Value})
		}
	}
	if _, ok := lookup(headers, "Content-Type"); !ok && bodyText(r) != "" && r.Body.ContentType != "" {
		headers = append(headers, HeaderField{"Content-Type", r.Body.ContentType})
	}
	return headers
}

// ShellQuote writes the text between single quotes, ending and reopening them around each single quote,
// so nothing inside is interpreted by the shell.
func ShellQuote(text string) string {
	return "'" + strings.ReplaceAll(text, "'", `'\''`) + "'"
}

// Method names are HTTP tokens; most need no quotes, but !, $, &, | and others mean something to the shell.
func shellQuoteIfNeeded(text string) string {
	for _, r := range text {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || strings.ContainsRune("-._", r)) {
			return ShellQuote(text)
		}
	}
	return text
}

// A value starting with = would turn Name:=value into HTTPie's raw JSON field separator; a backslash
// escapes it, as HTTPie documents for separators in item values.
func escapeHTTPieValue(value string) string {
	if strings.HasPrefix(value, "=") {
		return `\` + value
	}
	return value
}
