package interchange

import (
	"regexp"
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/template"
)

// literalFate says how a destination reads literal text.
type literalFate uint8

const (
	// inert: the literal reads the same in the destination.
	inert literalFate = iota
	// ambiguous: written as is, but the destination may treat part of it as a reference.
	ambiguous
	// impossible: no inert form exists.
	impossible
)

// dialect is how a destination writes Tavo's template parts. Text is parsed with Tavo's grammar first;
// only references and the three dynamic values are translated, and literal text is escaped or reported,
// never turned into an active expression of the destination.
type dialect struct {
	// reference is the destination text for {{name}}, and whether every Tavo name maps exactly.
	reference func(name string) (string, bool)
	// dynamic maps Tavo's dynamic values (without $) to the destination's.
	dynamic map[string]string
	literal func(text string) (string, literalFate)
}

// doubleBraceDialect is Postman's and Bruno's {{name}}; literal {{ can't be escaped there.
var doubleBraceDialect = dialect{
	reference: func(name string) (string, bool) { return "{{" + name + "}}", true },
	dynamic:   map[string]string{"uuid": "{{$guid}}", "timestamp": "{{$timestamp}}", "isoTimestamp": "{{$isoTimestamp}}"},
	literal: func(text string) (string, literalFate) {
		if strings.Contains(text, "{{") {
			return text, ambiguous
		}
		return text, inert
	},
}

var (
	simpleNunjucksName = regexp.MustCompile(`^[A-Za-z0-9_]*$`)
	nunjucksEndRaw     = regexp.MustCompile(`\{%-?\s*endraw`)
)

// insomniaDialect: Insomnia renders every field with Nunjucks. Names go through "_", and literal text
// that holds template delimiters is wrapped in a raw block.
var insomniaDialect = dialect{
	reference: func(name string) (string, bool) {
		if simpleNunjucksName.MatchString(name) {
			return "{{ _." + name + " }}", true
		}
		return "{{ _['" + name + "'] }}", false
	},
	dynamic: map[string]string{"uuid": "{% uuid 'v4' %}", "timestamp": "{% now 'unix' %}", "isoTimestamp": "{% now 'iso-8601' %}"},
	literal: func(text string) (string, literalFate) {
		if !strings.Contains(text, "{{") && !strings.Contains(text, "{%") && !strings.Contains(text, "{#") {
			return text, inert
		}
		if nunjucksEndRaw.MatchString(text) {
			return text, impossible
		}
		return "{% raw %}" + text + "{% endraw %}", inert
	},
}

// translate writes text in the destination's syntax. transform changes literal text first (query
// encoding), so references are never encoded and escaped braces stay literal.
func (r *report) translate(text string, d dialect, entity Entity, fieldName string, transform func(string) string) string {
	if written, fate := d.literal(text); transform == nil && !template.ContainsSyntax(text) && fate == inert && written == text {
		return text
	}
	var out strings.Builder
	for _, part := range template.Parse(text) {
		switch part.Kind {
		case template.Text:
			literal := part.Value
			if transform != nil {
				literal = transform(literal)
			}
			written, fate := d.literal(literal)
			out.WriteString(written)
			switch fate {
			case ambiguous:
				r.add("literal-template-syntax", Lossy, entity, fieldName,
					"Literal “{{” text may be read as a variable reference by "+r.format+".",
					"Avoid literal double braces in exported requests.")
			case impossible:
				r.add("literal-template-syntax", Fatal, entity, fieldName,
					"The text contains template syntax that can't be kept literal in "+r.format+".",
					"Remove the template delimiters from this field, or export to another format.")
			}
		case template.Variable:
			written, exact := d.reference(part.Value)
			out.WriteString(written)
			if !exact {
				r.add("variable-name", Lossy, entity, fieldName,
					"The variable name “"+part.Value+"” uses characters "+r.format+" reads differently; it is written in a form that may not resolve the same way.")
			}
		case template.Dynamic:
			if written, ok := d.dynamic[part.Value]; ok {
				out.WriteString(written)
				r.add("dynamic-value", Lossy, entity, fieldName,
					"{{$"+part.Value+"}} becomes "+r.format+"'s equivalent, which may produce a new value at each occurrence; Tavo uses one value per send.")
			} else {
				out.WriteString("{{$" + part.Value + "}}")
				r.add("dynamic-value", Lossy, entity, fieldName, "{{$"+part.Value+"}} has no equivalent in "+r.format+" and is written as is.")
			}
		}
	}
	return out.String()
}

var standardMethods = map[string]bool{"GET": true, "POST": true, "PUT": true, "PATCH": true, "DELETE": true, "HEAD": true, "OPTIONS": true}

// reviewForeignRequest reports behavior a foreign destination can't be shown to reproduce (ADR 0008).
// Native export preserves all of it and skips this analysis.
func (r *report) reviewForeignRequest(document model.RequestDocument, defined map[string]bool) {
	http := document.HTTP
	entity := newEntity(KindRequest, document.ID, document.Name)
	format := r.format

	if !standardMethods[http.Method] {
		r.add("method-spelling", Lossy, entity, "method", "The method “"+http.Method+"” is not a standard upper-case method; "+format+" may change its spelling.")
	}
	if strings.Contains(http.URL, "?") {
		r.add("embedded-query", Lossy, entity, "URL", "The URL has its own query string. Tavo sends it before the query rows; "+format+" may encode or order it differently.")
	}
	if slices.ContainsFunc(sentQueryRows(http), func(row model.KeyValue) bool {
		return needsQueryEncoding(row.Name, true) || needsQueryEncoding(row.Value, false)
	}) {
		r.add("query-encoding", Lossy, entity, "query", "Query values contain characters Tavo percent-encodes when sending; "+format+" may encode them differently.")
	}
	if hasPathReference(http.URL) {
		r.add("path-interpolation", Lossy, entity, "URL", "Tavo percent-encodes variable values inserted into the URL path; "+format+" inserts them as written.")
	}
	counts := map[string]int{}
	repeated := false
	for _, h := range http.Headers {
		if h.Enabled && h.Name != "" {
			counts[strings.ToLower(h.Name)]++
			repeated = repeated || counts[strings.ToLower(h.Name)] > 1
		}
	}
	if repeated {
		r.add("repeated-header", Lossy, entity, "headers", "A header is repeated. Tavo sends each row as its own line (Cookie rows are joined); "+format+" may combine them.")
	}
	if http.Body.Type == model.BodyText {
		text, contentType := http.Body.Text, http.Body.ContentType
		header, hasHeader := contentTypeHeader(http)
		if hasHeader && contentType != "" && !strings.EqualFold(header, contentType) {
			r.add("content-type-conflict", Lossy, entity, "body", "The Content-Type header differs from the body type. Tavo sends the header; "+format+" may send either.")
		}
		if text == "" && contentType != "" {
			r.add("empty-body", Lossy, entity, "body", "The body is empty. Tavo then sends no body and no Content-Type; "+format+" may send the content type.")
		}
		if method := strings.ToUpper(http.Method); text != "" && (method == "GET" || method == "HEAD") {
			r.add("body-not-sent", Lossy, entity, "body", "Tavo sends this body with "+method+"; "+format+" may leave it out.")
		}
		effective := contentType
		if hasHeader {
			effective = header
		}
		if strings.Contains(strings.ToLower(effective), "json") &&
			slices.ContainsFunc(template.Parse(text), func(p template.Part) bool { return p.Kind == template.Variable }) {
			r.add("json-interpolation", Lossy, entity, "body", "Tavo escapes values inserted into JSON strings; "+format+" inserts them as written.")
		}
	}
	var undefined []string
	for _, text := range templateFields(http, false) {
		for _, p := range template.Parse(text) {
			if p.Kind == template.Variable && !defined[p.Value] && !slices.Contains(undefined, p.Value) {
				undefined = append(undefined, p.Value)
			}
		}
	}
	slices.Sort(undefined)
	for _, name := range undefined {
		r.add("undefined-variable", Lossy, entity, "{{"+name+"}}",
			"“"+name+"” is not defined in the exported collection or environments (it may be a global variable). Tavo blocks sending until it is set; "+format+" sends the text as written.",
			"Define it as a collection variable, or set it in "+format+" after import.")
	}
}

// foreignBindings are the variables written in one scope, with the ones the destination can't hold
// reported and left out. Within a Tavo scope the first enabled binding of a name wins.
func (r *report) foreignBindings(bindings []model.VariableBinding, entity Entity, scope string, keepsDisabled, keepsDescriptions bool) []model.VariableBinding {
	winners := map[string]bool{}
	var result []model.VariableBinding
	for _, b := range bindings {
		name := scope + " variable “" + b.Name + "”"
		if !b.Enabled && !keepsDisabled {
			r.add("disabled-variable", Lossy, entity, name, r.format+" can't keep a disabled variable; it is left out.")
			continue
		}
		if b.Enabled {
			if winners[b.Name] {
				r.add("duplicate-variable", Lossy, entity, name, "Another enabled “"+b.Name+"” comes first in this scope, so this one never applies in Tavo; it is left out.")
				continue
			}
			winners[b.Name] = true
		}
		if b.Secret {
			r.add("secret-unset", Lossy, entity, name,
				"Secrets are never exported. The variable is written without a value: "+r.format+" sends an empty value where Tavo would block until it is set.",
				"Set the credential in "+r.format+" after import.")
		}
		if template.ContainsSyntax(literalValue(b)) {
			r.add("nested-reference", Lossy, entity, name, "The value refers to other variables; "+r.format+" may resolve nested, missing or circular references differently.")
		}
		if b.Description != "" && !keepsDescriptions {
			r.add("description-dropped", Lossy, entity, name, r.format+" has no place for the description; it is left out.")
		}
		result = append(result, b)
	}
	return result
}

// literalValue is a binding's value as it is on disk: empty for a secret.
func literalValue(b model.VariableBinding) string {
	if b.Secret {
		return ""
	}
	return b.Value
}

func (r *report) reviewForeignEnvironment(environment model.EnvironmentDocument) {
	if environment.ConfirmBeforeSending {
		r.add("confirm-before-sending", Lossy, newEntity(KindEnvironment, environment.ID, environment.Name),
			"confirm before sending", r.format+" won't ask before sending with this environment.")
	}
}

// hasPathReference reports a reference in the URL path: after the first "/" that follows the scheme and
// host, which may themselves come from a leading variable, as in {{base}}/users/{{id}}.
func hasPathReference(url string) bool {
	after := 0
	if i := strings.Index(url, "://"); i >= 0 {
		after = i + 3
	}
	slash := strings.IndexByte(url[after:], '/')
	if slash < 0 {
		return false
	}
	return slices.ContainsFunc(template.Parse(url), func(p template.Part) bool { return p.Kind == template.Variable && p.Start > after+slash })
}

func needsQueryEncoding(text string, isName bool) bool {
	return slices.ContainsFunc(template.Parse(text), func(p template.Part) bool {
		return p.Kind == template.Text && model.EncodeQueryComponent(p.Value, isName) != p.Value
	})
}

// appendQuery adds already written query items to base, before any fragment.
func appendQuery(base string, items []string) string {
	if len(items) == 0 {
		return base
	}
	head, fragment := base, ""
	if i := strings.IndexByte(base, '#'); i >= 0 {
		head, fragment = base[:i], base[i:]
	}
	separator := "?"
	if strings.Contains(head, "?") {
		separator = "&"
		if strings.HasSuffix(head, "?") || strings.HasSuffix(head, "&") {
			separator = ""
		}
	}
	return head + separator + strings.Join(items, "&") + fragment
}

// sentQueryRows are the enabled rows Tavo sends: a row with neither name nor value is skipped.
func sentQueryRows(http model.HTTPRequest) []model.KeyValue {
	var out []model.KeyValue
	for _, row := range http.Query {
		if row.Enabled && !(row.Name == "" && row.Value == "") {
			out = append(out, row)
		}
	}
	return out
}

func contentTypeHeader(http model.HTTPRequest) (string, bool) {
	for _, h := range http.Headers {
		if h.Enabled && strings.EqualFold(h.Name, "Content-Type") {
			return h.Value, true
		}
	}
	return "", false
}

// templateFields are every text field that can hold references: URL, query and header names and values,
// and the body.
func templateFields(http model.HTTPRequest, enabledOnly bool) []string {
	fields := []string{http.URL}
	for _, rows := range [][]model.KeyValue{http.Query, http.Headers} {
		for _, row := range rows {
			if row.Enabled || !enabledOnly {
				fields = append(fields, row.Name, row.Value)
			}
		}
	}
	if http.Body.Type == model.BodyText {
		fields = append(fields, http.Body.Text)
	}
	return fields
}
