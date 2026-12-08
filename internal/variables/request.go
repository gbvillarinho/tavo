package variables

import (
	"encoding/json"
	"fmt"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/template"
	"slices"
	"sort"
	"strings"
)

// RequestResolution holds the request to send and a masked preview from one frozen context.
type RequestResolution struct {
	Request      model.HTTPRequest
	Display      model.HTTPRequest
	Problems     []Problem
	Warnings     []string
	References   []string
	secretValues map[string]struct{}
}

// CanSend reports whether variable resolution permits sending.
func (r RequestResolution) CanSend() bool { return len(r.Problems) == 0 }

// Redact masks substituted secrets in their raw, path, query, JSON and percent-encoded forms.
func (r RequestResolution) Redact(text string) string {
	values := make([]string, 0, len(r.secretValues))
	for v := range r.secretValues {
		values = append(values, v)
	}
	sort.Slice(values, func(i, j int) bool { return len(values[i]) > len(values[j]) })
	for _, v := range values {
		forms := []string{v, encodePathValue(v), encodeQueryValue(v), escapeJSONString(v), percentEncode(v, "", false)}
		for _, f := range forms {
			if f != "" {
				text = strings.ReplaceAll(text, f, Mask)
			}
		}
	}
	return text
}

func (c Context) ResolveRequest(request model.HTTPRequest, lookup func(SecretRef) SecretLookup) RequestResolution {
	return c.resolveRequest(request, lookup, nil)
}
func (c Context) ResolveRequestWithSecretPlaceholders(request model.HTTPRequest, lookup func(SecretRef) SecretLookup) RequestResolution {
	return c.resolveRequest(request, lookup, func(name string) string { return "{{" + name + "}}" })
}
func (c Context) resolveRequest(request model.HTTPRequest, lookup func(SecretRef) SecretLookup, secretDisplay func(string) string) RequestResolution {
	r := newResolver(c, lookup, secretDisplay)
	real, display := request, request
	if template.ContainsSyntax(request.URL) {
		var a, b strings.Builder
		for _, p := range r.pieces(request.URL) {
			v := p.real
			prefix := a.String()
			if !p.literal {
				if i := strings.Index(prefix, "://"); i >= 0 && strings.Contains(prefix[i+3:], "/") {
					v = encodePathValue(v)
				}
			}
			a.WriteString(v)
			b.WriteString(p.display)
		}
		real.URL = a.String()
		display.URL = b.String()
	}
	resolveRows := func(rows []model.KeyValue) ([]model.KeyValue, []model.KeyValue) {
		a, b := slices.Clone(rows), slices.Clone(rows)
		for i, row := range rows {
			if row.Enabled {
				n, v := r.expand(row.Name), r.expand(row.Value)
				a[i].Name = n.real
				a[i].Value = v.real
				b[i].Name = n.display
				b[i].Value = v.display
			}
		}
		return a, b
	}
	real.Query, display.Query = resolveRows(request.Query)
	real.Headers, display.Headers = resolveRows(request.Headers)
	var warnings []string
	if request.Body.Type == model.BodyText {
		contentType := request.Body.ContentType
		for _, h := range real.Headers {
			if h.Enabled && strings.EqualFold(h.Name, "Content-Type") {
				contentType = h.Value
				break
			}
		}
		pieces := r.pieces(request.Body.Text)
		var a, b strings.Builder
		inString, escaped, substituted := false, false, false
		isJSON := strings.Contains(strings.ToLower(contentType), "json")
		for _, p := range pieces {
			if p.literal {
				if isJSON {
					for _, ch := range p.real {
						if escaped {
							escaped = false
						} else if ch == '\\' && inString {
							escaped = true
						} else if ch == '"' {
							inString = !inString
						}
					}
				}
				a.WriteString(p.real)
				b.WriteString(p.display)
			} else {
				substituted = true
				if isJSON && inString {
					a.WriteString(escapeJSONString(p.real))
					b.WriteString(escapeJSONString(p.display))
				} else {
					a.WriteString(p.real)
					b.WriteString(p.display)
				}
			}
		}
		real.Body.Text = a.String()
		display.Body.Text = b.String()
		if isJSON && substituted && !json.Valid([]byte(real.Body.Text)) {
			warnings = append(warnings, "The body is not valid JSON after variable substitution.")
		}
	}
	return RequestResolution{Request: real, Display: display, Problems: append(slices.Clone(c.Problems), r.problems...), Warnings: warnings, References: r.references, secretValues: r.secretValues}
}

func escapeJSONString(s string) string {
	var b strings.Builder
	for _, r := range s {
		switch r {
		case '"':
			b.WriteString(`\"`)
		case '\\':
			b.WriteString(`\\`)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		default:
			if r < 0x20 {
				fmt.Fprintf(&b, `\u%04X`, r)
			} else {
				b.WriteRune(r)
			}
		}
	}
	return b.String()
}
func encodePathValue(s string) string  { return percentEncode(s, "-._~!$&'()*+,;=:@/", true) }
func encodeQueryValue(s string) string { return percentEncode(s, "-._~!$'()*+,;=:@/?", true) }
func percentEncode(s, allowed string, preserveEscapes bool) string {
	var b strings.Builder
	hex := func(c byte) bool { return c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F' }
	for i := 0; i < len(s); i++ {
		c := s[i]
		if preserveEscapes && c == '%' && i+2 < len(s) && hex(s[i+1]) && hex(s[i+2]) {
			b.WriteString(s[i : i+3])
			i += 2
		} else if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || strings.ContainsRune(allowed, rune(c)) {
			b.WriteByte(c)
		} else {
			fmt.Fprintf(&b, "%%%02X", c)
		}
	}
	return b.String()
}
