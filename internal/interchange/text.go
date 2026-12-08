package interchange

import (
	"regexp"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/template"
)

// Text conversions shared by the readers: reference syntaxes, URLs and form bodies.

func isUTF8(data []byte) bool { return utf8.Valid(data) }

// dynamicNames are the dynamic values of Postman and Bruno with an exact Tavo counterpart.
var dynamicNames = map[string]string{"guid": "uuid", "randomUUID": "uuid", "uuid": "uuid", "timestamp": "timestamp", "isoTimestamp": "isoTimestamp"}

// doubleBrace converts Postman and Bruno references, which are {{name}} like Tavo's. Their dynamic values
// with a Tavo equivalent are renamed; other names are reported, because Tavo would block or send them
// literally.
func (r *report) doubleBrace(text string, entity Entity, fieldName string) string {
	if !strings.Contains(text, "{{") {
		return text
	}
	var out strings.Builder
	rest := text
	for {
		open := strings.Index(rest, "{{")
		if open < 0 {
			break
		}
		length := strings.Index(rest[open+2:], "}}")
		if length < 0 {
			break
		}
		out.WriteString(rest[:open])
		inner := rest[open+2 : open+2+length]
		rest = rest[open+4+length:]
		if dynamic, ok := strings.CutPrefix(inner, "$"); ok {
			if tavo, ok := dynamicNames[dynamic]; ok {
				out.WriteString("{{$" + tavo + "}}")
				continue
			}
			r.add("dynamic-value", Lossy, entity, fieldName,
				"{{"+inner+"}} has no Tavo equivalent. Tavo won't send the request until it is replaced.",
				"Use {{$uuid}}, {{$timestamp}} or {{$isoTimestamp}}, or a variable.")
		} else if !template.IsValidName(inner) {
			r.add("variable-name", Lossy, entity, fieldName,
				"“"+inner+"” is not a valid Tavo variable name, so {{"+inner+"}} is sent as written.",
				"Rename the variable using letters, digits, “_”, “.” and “-”.")
		} else if strings.HasPrefix(inner, "process.env.") {
			r.add("process-env", Lossy, entity, fieldName,
				"{{"+inner+"}} reads Bruno's .env file, which is not imported. Define a variable with this name, or a secret.")
		}
		out.WriteString("{{" + inner + "}}")
	}
	out.WriteString(rest)
	return out.String()
}

// escapeLiteral writes literal text so Tavo sends it unchanged: {{ becomes \{{.
func escapeLiteral(text string) string { return strings.ReplaceAll(text, "{{", `\{{`) }

var (
	nunjucksOpen    = regexp.MustCompile(`\{\{|\{%`)
	nunjucksRawEnd  = regexp.MustCompile(`\{%-?\s*endraw\s*-?%\}`)
	nunjucksIndexed = regexp.MustCompile(`^_\[\s*['"](.+)['"]\s*\]$`)
)

// nunjucks converts Insomnia's templates. Plain references and the uuid/now tags translate; anything else
// (filters, response chaining, prompts) can't run in Tavo and is reported.
func (r *report) nunjucks(text string, entity Entity, fieldName string) string {
	if !strings.Contains(text, "{{") && !strings.Contains(text, "{%") {
		return text
	}
	var out strings.Builder
	rest := text
	for {
		match := nunjucksOpen.FindStringIndex(rest)
		if match == nil {
			break
		}
		open := match[0]
		isTag := rest[open:match[1]] == "{%"
		closing := "}}"
		if isTag {
			closing = "%}"
		}
		length := strings.Index(rest[match[1]:], closing)
		if length < 0 {
			break
		}
		out.WriteString(escapeLiteral(rest[:open]))
		end := match[1] + length + 2
		inner := trimSpaces(rest[match[1] : match[1]+length])
		whole := rest[open:end]
		rest = rest[end:]
		if isTag {
			var words []string
			for _, w := range strings.Fields(inner) {
				words = append(words, strings.Trim(w, `'",`))
			}
			words = append(words, "", "")
			switch {
			case words[0] == "raw":
				// Everything up to endraw is literal.
				if raw := nunjucksRawEnd.FindStringIndex(rest); raw != nil {
					out.WriteString(escapeLiteral(rest[:raw[0]]))
					rest = rest[raw[1]:]
				}
			case words[0] == "uuid":
				out.WriteString("{{$uuid}}")
			case words[0] == "now" && words[1] == "iso-8601":
				out.WriteString("{{$isoTimestamp}}")
			case words[0] == "now" && words[1] == "unix":
				out.WriteString("{{$timestamp}}")
			default:
				out.WriteString(escapeLiteral(whole))
				r.add("template-tag", Lossy, entity, fieldName,
					"The Insomnia template tag “"+words[0]+"” can't run in Tavo; it is kept as text.",
					"Replace it with a variable or a dynamic value.")
			}
			continue
		}
		name := inner
		if after, ok := strings.CutPrefix(name, "_."); ok {
			name = after
		} else if m := nunjucksIndexed.FindStringSubmatch(name); m != nil {
			name = m[1]
		}
		if template.IsValidName(name) {
			out.WriteString("{{" + name + "}}")
		} else {
			out.WriteString(escapeLiteral(whole))
			r.add("template-expression", Lossy, entity, fieldName,
				"The Insomnia expression “"+inner+"” can't be evaluated by Tavo; it is kept as text.",
				"Replace it with a variable reference.")
		}
	}
	out.WriteString(escapeLiteral(rest))
	return out.String()
}

// splitQuery separates url into the part before the query and the raw name=value pairs, in order. Values
// stay as written (percent escapes included): Tavo keeps valid escapes when it sends a query row.
func splitQuery(url string) (string, []model.KeyValue) {
	url, _, _ = strings.Cut(url, "#")
	base, query, found := strings.Cut(url, "?")
	rows := []model.KeyValue{}
	if found {
		for pair := range strings.SplitSeq(query, "&") {
			if pair == "" {
				continue
			}
			name, value, _ := strings.Cut(pair, "=")
			rows = append(rows, row(name, value))
		}
	}
	return base, rows
}

const formContentType = "application/x-www-form-urlencoded"

// formBody encodes the enabled fields. References stay as written, so their values are inserted unencoded
// when Tavo sends the body; that is reported.
func (r *report) formBody(fields []model.KeyValue, entity Entity) model.Body {
	var pairs []string
	disabled := false
	for _, f := range fields {
		if f.Enabled {
			pairs = append(pairs, formEncode(f.Name)+"="+formEncode(f.Value))
		} else {
			disabled = true
		}
	}
	if disabled {
		r.add("form-disabled-field", Lossy, entity, "body", "Tavo sends this form as text, which has no disabled fields; disabled fields were left out.")
	}
	text := strings.Join(pairs, "&")
	r.add("form-as-text", Info, entity, "body", "The form fields became an encoded text body.")
	if template.ContainsSyntax(text) {
		r.add("form-references", Lossy, entity, "body", "Variable values inserted into the form text are sent as they are, not form-encoded.")
	}
	return textBody(text, formContentType)
}

func formEncode(text string) string {
	var out strings.Builder
	for _, part := range template.Parse(text) {
		switch part.Kind {
		case template.Text:
			words := strings.Split(part.Value, " ")
			for i, word := range words {
				words[i] = model.PercentEncode(word, "-._*", false)
			}
			out.WriteString(strings.Join(words, "+"))
		case template.Variable:
			out.WriteString("{{" + part.Value + "}}")
		case template.Dynamic:
			out.WriteString("{{$" + part.Value + "}}")
		}
	}
	return out.String()
}

type pathValue struct{ name, value string }

// substitutePathVariables replaces ":name" path segments with their values, as Postman and Bruno do when
// they send. A segment without a value stays as written and is reported.
func (r *report) substitutePathVariables(url string, values []pathValue, entity Entity) string {
	if len(values) == 0 {
		return url
	}
	after := 0
	if i := strings.Index(url, "://"); i >= 0 {
		after = i + 3
	}
	slash := strings.IndexByte(url[after:], '/')
	if slash < 0 {
		return url
	}
	head, path := url[:after+slash], url[after+slash:]
	segments := strings.Split(path, "/")
	for i, segment := range segments {
		name, ok := strings.CutPrefix(segment, ":")
		if !ok {
			continue
		}
		index := slices.IndexFunc(values, func(v pathValue) bool { return v.name == name })
		if index < 0 {
			continue
		}
		if values[index].value == "" {
			r.add("path-variable", Lossy, entity, "URL",
				"The path variable “"+segment+"” has no value, so it is sent as written.", "Replace it with a value or a {{variable}}.")
			continue
		}
		segments[i] = values[index].value
	}
	r.add("path-variable", Info, entity, "URL", "Path variables were written into the URL with their values.")
	return head + strings.Join(segments, "/")
}

// description is text that is either a string or {content: …}.
func description(value *node) string {
	if s, ok := value.str(); ok {
		return s
	}
	return value.get("content").asString()
}

// graphQLBody is GraphQL as the JSON body it is sent as.
func graphQLBody(query, variables string) model.Body {
	variables = strings.TrimSpace(variables)
	if variables == "" {
		variables = "{}"
	}
	return textBody("{\n  \"query\": "+jsonString(query)+",\n  \"variables\": "+variables+"\n}", "application/json")
}

// requestPath is the host and path of a URL, for naming an imported request.
func requestPath(url string) string {
	_, rest, ok := strings.Cut(url, "://")
	if !ok {
		return url
	}
	authority, path, hasPath := strings.Cut(rest, "/")
	if at := strings.LastIndexByte(authority, '@'); at >= 0 {
		authority = authority[at+1:]
	}
	if colon := strings.LastIndexByte(authority, ':'); colon >= 0 && !strings.Contains(authority[colon:], "]") {
		authority = authority[:colon]
	}
	if hasPath {
		return authority + "/" + unescapedOr(path)
	}
	return authority
}

// scripts reports code that is never imported or run.
func (r *report) scripts(entity Entity, kind ...string) {
	what := "Scripts"
	if len(kind) > 0 {
		what = kind[0]
	}
	r.add("scripts", Lossy, entity, "scripts",
		what+" are not imported and never run: Tavo doesn't run imported code.", "Recreate the behavior by hand if you need it.")
}

func (r *report) unsupportedBody(kind string, entity Entity) {
	r.add("body-unsupported", Lossy, entity, "body",
		kind+" bodies are not supported yet, so the request is imported without a body.", "Add the body by hand before sending.")
}

func (r *report) folderVariables(entity Entity) {
	r.add("folder-variables", Lossy, entity, "variables",
		"Tavo has no folder variables yet; they were not imported.", "Add them as collection or environment variables.")
}

// authName is the readable name of an authentication type Tavo doesn't have.
func authName(kind string) string {
	names := map[string]string{
		"oauth2": "OAuth 2.0", "oauth1": "OAuth 1.0", "digest": "Digest", "awsv4": "AWS Signature", "iam": "AWS IAM", "hawk": "Hawk",
		"ntlm": "NTLM", "wsse": "WSSE", "akamai": "Akamai EdgeGrid", "edgegrid": "Akamai EdgeGrid", "akamai-edgegrid": "Akamai EdgeGrid",
		"jwt": "JWT Bearer", "asap": "ASAP", "netrc": "Netrc", "singleToken": "Single token",
	}
	if name, ok := names[kind]; ok {
		return name
	}
	return "“" + kind + "”"
}

func unsupportedAuth(kind string) importedAuth {
	return importedAuth{kind: authUnsupported, first: authName(kind)}
}

func bearer(token, prefix string) importedAuth {
	return importedAuth{kind: authBearer, first: token, second: prefix}
}

func basic(username, password string) importedAuth {
	return importedAuth{kind: authBasic, first: username, second: password}
}

func apiKey(name, value string, inQuery bool) importedAuth {
	return importedAuth{kind: authAPIKey, first: name, second: value, inQuery: inQuery}
}

var (
	inheritAuth = importedAuth{kind: authInherit}
	noAuth      = importedAuth{kind: authNone}
)
