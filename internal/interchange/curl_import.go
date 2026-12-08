package interchange

import (
	"context"
	"slices"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/gbvillarinho/tavo/internal/model"
)

// One curl command, read as a POSIX shell would split it (single, double and $'…' quotes, backslash
// escapes and line continuations) but never run: command and variable substitution, pipes, redirection
// and several commands are refused, and curl options that read files (-d @file, -K) are reported, not
// followed. {{name}} stays a Tavo reference, which is how Tavo's own cURL export writes them.

// LooksLikeCurl reports whether text looks like a curl command, for the URL field and import detection.
func LooksLikeCurl(text string) bool {
	words := strings.Fields(text)
	if len(words) == 0 {
		return false
	}
	first := words[0]
	lower := strings.ToLower(first)
	return lower == "curl" || lower == "curl.exe" || strings.HasPrefix(first, "/") && strings.HasSuffix(first, "/curl")
}

// CurlRequest is the request a pasted command describes, for the editor: nothing is saved or sent, and the
// save prompt still guards credentials. Findings say what was not kept.
func CurlRequest(ctx context.Context, text string) (model.HTTPRequest, []Finding, error) {
	plan, err := PlanImport(ctx, ImportSource{Text: text, Name: "cURL"}, ImportOptions{Credentials: CredentialsPlainText})
	if err != nil {
		return model.HTTPRequest{}, nil, err
	}
	requests := plan.Content.Requests()
	if plan.Format != ImportCurl || len(requests) == 0 {
		return model.HTTPRequest{}, nil, unsupported("The text is not a curl command.")
	}
	findings := slices.DeleteFunc(plan.Findings, func(f Finding) bool { return f.Code == "credential-plain-text" })
	return requests[0].HTTP, findings, nil
}

// Options whose argument is consumed; the value matters only for the ones handled below.
const curlShortWithArgument = "XHdFuAebcomxTwKErUDCyYzPQt"

var curlLongWithArgument = wordSet(`request header data data-raw data-binary data-ascii data-urlencode json form form-string user
	user-agent referer cookie cookie-jar output max-time connect-timeout proxy upload-file write-out config cert key cacert capath url
	oauth2-bearer max-redirs proto proto-redir retry retry-delay retry-max-time resolve connect-to interface limit-rate range proxy-user
	dump-header continue-at speed-limit speed-time time-cond ftp-port quote telnet-option cert-type key-type pass ciphers noproxy
	unix-socket abstract-unix-socket aws-sigv4 variable url-query expect100-timeout happy-eyeballs-timeout-ms keepalive-time local-port
	dns-servers doh-url pinnedpubkey request-target service-name sasl-authzid socks5 socks5-hostname socks4 socks4a preproxy tls-max
	trace trace-ascii stderr create-file-mode etag-save etag-compare`)

// curlQuiet options are written by Tavo's own export or irrelevant to what is sent.
var curlQuiet = wordSet(`q disable globoff g proto proto-redir location L max-redirs s silent S show-error i include v verbose f fail
	fail-with-body o output O remote-name w write-out # progress-bar N no-buffer compressed n netrc netrc-optional http1.1 http2
	http2-prior-knowledge http1.0 http3 m max-time connect-timeout retry retry-delay retry-max-time D dump-header trace trace-ascii stderr`)

func wordSet(words string) map[string]bool {
	out := map[string]bool{}
	for _, w := range strings.Fields(words) {
		out[w] = true
	}
	return out
}

type curlCommand struct {
	report *report
	entity Entity

	method                           string
	hasMethod                        bool
	urls, data, json                 []string
	hasForm, isHead, asQuery, upload bool
	headers                          []model.KeyValue
	user, bearer                     *string
}

func (c *curlCommand) note(code string, severity Severity, fieldName, message string, remedy ...string) {
	c.report.add(code, severity, c.entity, fieldName, message, remedy...)
}

func (c *curlCommand) handle(option, value string) error {
	switch option {
	case "X", "request":
		c.method, c.hasMethod = value, true
	case "H", "header":
		if strings.HasPrefix(value, "@") {
			spelled := "--header"
			if option == "H" {
				spelled = "-H"
			}
			c.note("curl-file", Lossy, "header", "Headers read from a file ("+spelled+" @file) are not imported; Tavo doesn't read files named in a command.")
			return nil
		}
		if name, headerValue, ok := strings.Cut(value, ":"); ok {
			name, headerValue = trimSpaces(name), trimSpaces(headerValue)
			if headerValue == "" {
				c.note("curl-header-removal", Lossy, "header “"+name+"”", "curl uses an empty “"+name+":” to remove a header it would add; Tavo has no such setting, so it was skipped.")
			} else {
				c.headers = append(c.headers, row(name, headerValue))
			}
		} else if name, ok := strings.CutSuffix(value, ";"); ok {
			c.headers = append(c.headers, row(trimSpaces(name), ""))
		} else {
			c.note("curl-header", Lossy, "header", "“"+value+"” is not a header (“Name: value”), so it was skipped.")
		}
	case "d", "data", "data-ascii", "data-binary":
		if strings.HasPrefix(value, "@") {
			c.note("curl-file", Lossy, "body", "The body is read from a file ("+value+"); Tavo doesn't read files named in a command, so the request is imported without it.",
				"Paste the file's content into the body.")
			value = ""
		}
		c.data = append(c.data, value)
	case "data-raw":
		c.data = append(c.data, value)
	case "data-urlencode":
		if before, _, ok := strings.Cut(value, "@"); ok && !strings.Contains(before, "=") {
			c.note("curl-file", Lossy, "body", "Form data read from a file is not imported.")
			return nil
		}
		encode := func(s string) string { return model.PercentEncode(s, "-._~", false) }
		if name, content, ok := strings.Cut(value, "="); ok {
			if name != "" {
				name += "="
			}
			c.data = append(c.data, name+encode(content))
		} else {
			c.data = append(c.data, encode(value))
		}
	case "json":
		if strings.HasPrefix(value, "@") {
			c.note("curl-file", Lossy, "body", "The JSON body is read from a file; it is not imported.")
			value = ""
		}
		c.json = append(c.json, value)
	case "F", "form", "form-string":
		c.hasForm = true
	case "u", "user":
		c.user = &value
	case "oauth2-bearer":
		c.bearer = &value
	case "A", "user-agent":
		c.headers = append(c.headers, row("User-Agent", value))
	case "e", "referer":
		c.headers = append(c.headers, row("Referer", strings.TrimSuffix(value, ";auto")))
	case "b", "cookie":
		if strings.Contains(value, "=") {
			c.headers = append(c.headers, row("Cookie", value))
		} else {
			c.note("curl-file", Lossy, "cookie", "Cookies read from a file are not imported.")
		}
	case "G", "get":
		c.asQuery = true
	case "I", "head":
		c.isHead = true
	case "url":
		c.urls = append(c.urls, value)
	case "T", "upload-file":
		c.upload = true
		c.note("curl-file", Lossy, "body", "Uploading a file is not supported; the request is imported without a body.")
	case "k", "insecure":
		c.note("curl-insecure", Security, "TLS", "The command turns off certificate verification. Tavo keeps verification on, so the request may fail where curl would not.")
	case "K", "config":
		c.note("curl-file", Lossy, "config", "Options read from a config file are not imported; Tavo doesn't read files named in a command.")
	case "x", "proxy", "cert", "E", "key", "cacert", "capath", "resolve", "connect-to", "unix-socket", "digest", "ntlm", "negotiate", "aws-sigv4", "proxy-user":
		c.note("curl-option", Lossy, "--"+option, "This option is not supported, so it was ignored and the request may behave differently.")
	case "next", ":":
		return unsupported("The command describes several requests (--next). Import them one at a time.")
	default:
		if !curlQuiet[option] {
			c.note("curl-option", Info, "--"+option, "This option doesn't change the request Tavo sends, or isn't supported, so it was ignored.")
		}
	}
	return nil
}

func (c *curlCommand) readWords(words []string) error {
	endOfOptions := false
	for index := 0; index < len(words); {
		word := words[index]
		index++
		if endOfOptions || !strings.HasPrefix(word, "-") || word == "-" {
			c.urls = append(c.urls, word)
			continue
		}
		if word == "--" {
			endOfOptions = true
			continue
		}
		next := func(option string) (string, error) {
			if index >= len(words) {
				return "", malformed("The option " + option + " needs a value.")
			}
			index++
			return words[index-1], nil
		}
		if long, ok := strings.CutPrefix(word, "--"); ok {
			name, argument, hasArgument := strings.Cut(long, "=")
			if !hasArgument && curlLongWithArgument[name] {
				var err error
				if argument, err = next("--" + name); err != nil {
					return err
				}
			}
			if strings.HasPrefix(name, "no-") && !curlLongWithArgument[name] {
				continue
			}
			if err := c.handle(name, argument); err != nil {
				return err
			}
			continue
		}
		// A cluster of short options; one that takes a value ends the cluster.
		for i, option := range word[1:] {
			if strings.ContainsRune(curlShortWithArgument, option) {
				argument := word[1+i+utf8.RuneLen(option):]
				if argument == "" {
					var err error
					if argument, err = next("-" + string(option)); err != nil {
						return err
					}
				}
				if err := c.handle(string(option), argument); err != nil {
					return err
				}
				break
			}
			if err := c.handle(string(option), ""); err != nil {
				return err
			}
		}
	}
	return nil
}

func parseCurl(text string, r *report) (*draftRequest, error) {
	words, err := splitShellWords(text)
	if err != nil {
		return nil, err
	}
	if len(words) == 0 || !LooksLikeCurl(words[0]) {
		return nil, unsupported("The text is not a curl command.")
	}
	request := newDraftRequest("")
	request.auth = noAuth
	c := &curlCommand{report: r, entity: newEntity(KindRequest, request.id, "cURL request")}
	if err := c.readWords(words[1:]); err != nil {
		return nil, err
	}
	if len(c.urls) == 0 {
		return nil, malformed("The curl command has no URL.")
	}
	url := c.urls[0]
	if len(c.urls) > 1 {
		c.note("curl-urls", Lossy, "URL", "The command has "+strconv.Itoa(len(c.urls))+" URLs; only the first was imported.")
	}
	if !strings.Contains(url, "://") && !strings.HasPrefix(url, "{{") {
		url = "http://" + url
	}

	body := strings.Join(c.data, "&") + strings.Join(c.json, "")
	headers := c.headers
	named := func(name string) func(model.KeyValue) bool {
		return func(h model.KeyValue) bool { return strings.EqualFold(h.Name, name) }
	}
	if len(c.json) > 0 && !slices.ContainsFunc(headers, named("Accept")) {
		headers = append(headers, row("Accept", "application/json"))
	}
	// Tavo keeps a body's type with the body; a single Content-Type header becomes it.
	contentType := formContentType
	if len(c.json) > 0 {
		contentType = "application/json"
	}
	hasBody := len(c.data) > 0 || len(c.json) > 0
	count := 0
	for _, h := range headers {
		if named("Content-Type")(h) {
			count++
		}
	}
	if hasBody && !c.asQuery && count == 1 {
		i := slices.IndexFunc(headers, named("Content-Type"))
		contentType = headers[i].Value
		headers = slices.Delete(headers, i, i+1)
	}
	base, query := splitQuery(url)
	if c.asQuery && body != "" {
		_, fromBody := splitQuery("?" + body)
		query = append(query, fromBody...)
		body = ""
	}
	if c.hasForm {
		r.unsupportedBody("Multipart form (-F)", c.entity)
	}
	switch {
	case c.hasMethod:
		request.http.Method = c.method
	case c.isHead:
		request.http.Method = "HEAD"
	case c.asQuery:
		request.http.Method = "GET"
	case c.upload:
		request.http.Method = "PUT"
	case hasBody || c.hasForm:
		request.http.Method = "POST"
	}
	text2 := func(value, fieldName string) string { return r.doubleBrace(value, c.entity, fieldName) }
	request.http.URL = text2(base, "URL")
	for _, q := range query {
		request.http.Query = append(request.http.Query, row(text2(q.Name, "query"), text2(q.Value, "query")))
	}
	for _, h := range headers {
		request.http.Headers = append(request.http.Headers, row(h.Name, text2(h.Value, "header “"+h.Name+"”")))
	}
	if hasBody && !c.asQuery {
		// curl sends -d data as a form unless a Content-Type header says otherwise.
		request.http.Body = textBody(text2(body, "body"), text2(contentType, "Content-Type"))
	}
	if c.bearer != nil {
		request.auth = bearer(*c.bearer, "Bearer")
	} else if c.user != nil {
		name, password, ok := strings.Cut(*c.user, ":")
		if !ok {
			c.note("curl-password", Lossy, "authentication", "curl would ask for the password; the credentials were imported with an empty password.")
		}
		request.auth = basic(name, password)
	}
	request.name = request.http.Method + " " + requestPath(base)
	return request, nil
}

// splitShellWords splits text into shell words without running anything. It works on bytes: every
// character the shell treats specially is ASCII, so other characters pass through whole.
func splitShellWords(text string) ([]string, error) {
	refuse := func(what string) error {
		return unsupported("The command uses " + what + ", which Tavo doesn't run. Paste a plain curl command with literal values.")
	}
	var words []string
	var current strings.Builder
	inWord := false
	finish := func() {
		if inWord {
			words = append(words, current.String())
		}
		current.Reset()
		inWord = false
	}
	for index := 0; index < len(text); {
		c := text[index]
		index++
		switch c {
		case ' ', '\t', '\r':
			finish()
		case '\n':
			finish()
			// A newline ends the command; only blank space or comments may follow.
			rest := strings.TrimFunc(text[index:], unicode.IsSpace)
			if rest != "" && !strings.HasPrefix(rest, "#") {
				return nil, refuse("several lines or commands")
			}
			index = len(text)
		case '\\':
			if index >= len(text) {
				return nil, malformed("The command ends with a backslash.")
			}
			next := text[index]
			index++
			if next == '\n' {
				continue
			}
			if next == '\r' && index < len(text) && text[index] == '\n' {
				index++
				continue
			}
			current.WriteByte(next)
			inWord = true
		case '\'':
			inWord = true
			end := strings.IndexByte(text[index:], '\'')
			if end < 0 {
				return nil, malformed("A single quote is not closed.")
			}
			current.WriteString(text[index : index+end])
			index += end + 1
		case '"':
			inWord = true
			closed := false
			for index < len(text) && !closed {
				inner := text[index]
				index++
				switch {
				case inner == '"':
					closed = true
				case inner == '$' || inner == '`':
					return nil, refuse("variable or command substitution inside double quotes")
				case inner == '\\' && index < len(text) && strings.IndexByte("$`\"\\\n", text[index]) >= 0:
					if text[index] != '\n' {
						current.WriteByte(text[index])
					}
					index++
				default:
					current.WriteByte(inner)
				}
			}
			if !closed {
				return nil, malformed("A double quote is not closed.")
			}
		case '$':
			if index >= len(text) || text[index] != '\'' {
				return nil, refuse("variable or command substitution")
			}
			inWord = true
			word, end, err := ansiC(text, index+1)
			if err != nil {
				return nil, err
			}
			current.WriteString(word)
			index = end
		case '`':
			return nil, refuse("command substitution")
		case '|', ';', '&', '<', '>', '(', ')':
			return nil, refuse("pipes, redirection or several commands")
		default:
			if c == '#' && !inWord {
				// A comment runs to the end of the line.
				for index < len(text) && text[index] != '\n' {
					index++
				}
				continue
			}
			if c == '^' && (index == len(text) || text[index] == '\n' || text[index] == '\r') {
				return nil, unsupported("This looks like a Windows command prompt command. Copy the request as cURL (bash) instead.")
			}
			current.WriteByte(c)
			inWord = true
		}
	}
	finish()
	return words, nil
}

// ansiC reads the body of a $'…' word starting after the opening quote, and returns the position after the
// closing one.
func ansiC(text string, index int) (string, int, error) {
	var out strings.Builder
	simple := map[byte]byte{'n': '\n', 't': '\t', 'r': '\r', 'a': 7, 'b': 8, 'e': 27, 'E': 27, 'f': 12, 'v': 11, '\\': '\\', '\'': '\'', '"': '"', '?': '?'}
	for index < len(text) {
		c := text[index]
		index++
		if c == '\'' {
			return out.String(), index, nil
		}
		if c != '\\' || index >= len(text) {
			out.WriteByte(c)
			continue
		}
		escape := text[index]
		index++
		if b, ok := simple[escape]; ok {
			out.WriteByte(b)
			continue
		}
		radix, limit, digits := 8, 3, ""
		switch {
		case escape == 'x':
			radix, limit = 16, 2
		case escape == 'u':
			radix, limit = 16, 4
		case escape == 'U':
			radix, limit = 16, 8
		case escape >= '1' && escape <= '7':
			digits = string(escape)
		case escape == '0':
		default:
			out.WriteByte('\\')
			out.WriteByte(escape)
			continue
		}
		for len(digits) < limit && index < len(text) {
			if _, err := strconv.ParseUint(text[index:index+1], radix, 8); err != nil {
				break
			}
			digits += text[index : index+1]
			index++
		}
		value, _ := strconv.ParseUint(digits, radix, 32)
		// shortcut: \xHH becomes the code point U+00HH, as in the Swift app; exact for ASCII.
		if value <= unicode.MaxRune && utf8.ValidRune(rune(value)) {
			out.WriteRune(rune(value))
		}
	}
	return "", 0, malformed("A $'…' quote is not closed.")
}
