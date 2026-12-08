package transport

import (
	"errors"
	"fmt"
	"net/url"
	"strings"
	"unicode"

	"github.com/gbvillarinho/tavo/internal/model"
)

// A request that cannot be sent as configured fails with a message that names the field to fix.

type prepared struct {
	method string
	url    *url.URL
	// headers keep the user's order and casing; repeated fields are separate entries.
	headers  []HeaderField
	body     string
	warnings []string
}

// Fields that RFC 9110 defines as a single value; repeating them is an error rather than something to merge.
var singletonFields = map[string]bool{
	"host": true, "content-type": true, "content-length": true, "authorization": true, "proxy-authorization": true,
	"user-agent": true, "referer": true, "origin": true, "range": true, "if-modified-since": true,
	"if-unmodified-since": true, "date": true, "from": true, "max-forwards": true,
}

func prepare(request model.HTTPRequest, userAgent string) (prepared, error) {
	p := prepared{method: request.Method}
	if !isToken(request.Method) {
		return p, fmt.Errorf("“%s” is not a valid HTTP method name.", request.Method)
	}
	target, err := EffectiveURL(request)
	if err != nil {
		return p, err
	}
	p.url = target

	groups, err := headerGroups(request.Headers)
	if err != nil {
		return p, err
	}
	for _, g := range groups {
		lower := strings.ToLower(g.name)
		if len(g.values) > 1 && singletonFields[lower] {
			return p, fmt.Errorf("“%s” is set %d times, but HTTP allows only one value. Disable all but one.", g.name, len(g.values))
		}
		// RFC 6265 §5.4: cookies travel in one Cookie field joined by "; ". Other repeated fields are
		// sent as separate lines.
		if len(g.values) > 1 && lower == "cookie" {
			joined := strings.Join(g.values, "; ")
			p.warnings = append(p.warnings, fmt.Sprintf("“%s” is sent as one line (“%s”), as HTTP requires for cookies.", g.name, joined))
			g.values = []string{joined}
		}
		for _, v := range g.values {
			p.headers = append(p.headers, HeaderField{g.name, v})
		}
	}
	if _, ok := lookup(p.headers, "User-Agent"); !ok {
		p.headers = append(p.headers, HeaderField{"User-Agent", userAgent})
	}

	if body := request.Body; body.Type == model.BodyText && body.Text != "" {
		p.body = body.Text
		if upper := strings.ToUpper(p.method); upper == "GET" || upper == "HEAD" {
			p.warnings = append(p.warnings, BodyWarning(upper))
		}
		if body.ContentType != "" {
			if header, ok := lookup(p.headers, "Content-Type"); !ok {
				p.headers = append(p.headers, HeaderField{"Content-Type", body.ContentType})
			} else if !strings.EqualFold(header, body.ContentType) {
				p.warnings = append(p.warnings, fmt.Sprintf("The Content-Type header (“%s”) is sent instead of the body type (“%s”).", header, body.ContentType))
			}
		}
	}
	for _, h := range p.headers {
		if strings.ContainsFunc(h.Value, func(r rune) bool { return r != '\t' && unicode.IsControl(r) && r < 0x80 }) {
			return p, fmt.Errorf("The value of “%s” contains a control character, which HTTP does not allow.", h.Name)
		}
	}
	return p, nil
}

// BodyWarning says why a body with GET or HEAD may not do what the user expects. It is sent anyway.
func BodyWarning(method string) string {
	return "A body is sent with " + method + ", which many servers and proxies ignore or reject."
}

func lookup(headers []HeaderField, name string) (string, bool) {
	for _, h := range headers {
		if strings.EqualFold(h.Name, name) {
			return h.Value, true
		}
	}
	return "", false
}

type headerGroup struct {
	name   string
	values []string
}

// headerGroups groups the enabled headers case-insensitively, in first-appearance order, with their
// values in row order.
func headerGroups(rows []model.KeyValue) ([]headerGroup, error) {
	var groups []headerGroup
	positions := map[string]int{}
	for _, row := range rows {
		if !row.Enabled {
			continue
		}
		if row.Name == "" {
			if row.Value == "" {
				continue
			}
			return nil, errors.New("A header has a value but no name.")
		}
		if !isToken(row.Name) {
			return nil, fmt.Errorf("Header name “%s” contains characters HTTP does not allow.", row.Name)
		}
		if strings.ContainsAny(row.Value, "\r\n\x00") {
			return nil, fmt.Errorf("The value of “%s” contains a line break, which HTTP does not allow.", row.Name)
		}
		key := strings.ToLower(row.Name)
		if i, ok := positions[key]; ok {
			groups[i].values = append(groups[i].values, row.Value)
			continue
		}
		positions[key] = len(groups)
		groups = append(groups, headerGroup{row.Name, []string{row.Value}})
	}
	return groups, nil
}

// isToken reports a non-empty RFC 9110 token.
func isToken(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || strings.IndexByte("!#$%&'*+-.^_`|~", c) >= 0) {
			return false
		}
	}
	return true
}

func queryRows(rows []model.KeyValue) []model.KeyValue {
	var out []model.KeyValue
	for _, row := range rows {
		if row.Enabled && !(row.Name == "" && row.Value == "") {
			out = append(out, row)
		}
	}
	return out
}

func encodedRows(rows []model.KeyValue) []string {
	var items []string
	for _, row := range queryRows(rows) {
		items = append(items, model.EncodeQueryComponent(row.Name, true)+"="+model.EncodeQueryComponent(row.Value, false))
	}
	return items
}

// EffectiveURL is the URL that will be requested: URL plus the enabled query rows, without a fragment.
// Characters that may not appear are percent-encoded; valid %XX escapes are kept as typed.
func EffectiveURL(request model.HTTPRequest) (*url.URL, error) {
	trimmed := strings.TrimSpace(request.URL)
	if trimmed == "" {
		return nil, errors.New("Enter a URL.")
	}
	scheme, rest, ok := strings.Cut(trimmed, "://")
	invalid := fmt.Errorf("“%s” is not a valid URL. Include the scheme, for example http://localhost:8080.", trimmed)
	if !ok {
		return nil, invalid
	}
	if lower := strings.ToLower(scheme); lower != "http" && lower != "https" {
		return nil, errors.New("Only http and https URLs can be sent as HTTP requests.")
	}
	rest, _, _ = strings.Cut(rest, "#")
	end := strings.IndexAny(rest, "/?")
	if end < 0 {
		end = len(rest)
	}
	authority, rest := rest[:end], rest[end:]
	if strings.Contains(authority, "@") {
		return nil, errors.New("Remove the user name and password from the URL and send them in an Authorization header.")
	}
	if authority == "" || strings.HasPrefix(authority, ":") {
		return nil, errors.New("The URL has no host.")
	}
	if strings.ContainsFunc(authority, func(r rune) bool {
		return unicode.IsSpace(r) || unicode.IsControl(r) || strings.ContainsRune("<>\"{}|\\^`%", r)
	}) {
		return nil, invalid
	}
	// url.Parse checks the host and port syntax, including bracketed IPv6.
	checked, err := url.Parse("http://" + authority)
	if err != nil || checked.Hostname() == "" {
		return nil, invalid
	}

	path, query, hasQuery := strings.Cut(rest, "?")
	path = model.EncodePathValue(path)
	query = model.PercentEncode(query, "-._~!$&'()*+,;=:@/?", true)
	if items := encodedRows(request.Query); len(items) > 0 {
		if query != "" {
			items = append([]string{query}, items...)
		}
		query, hasQuery = strings.Join(items, "&"), true
	}
	unescaped, err := url.PathUnescape(path)
	if err != nil {
		return nil, invalid
	}
	return &url.URL{
		Scheme: strings.ToLower(scheme), Host: authority, Path: unescaped, RawPath: path,
		RawQuery: query, ForceQuery: hasQuery && query == "",
	}, nil
}
