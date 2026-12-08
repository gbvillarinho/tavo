// Package template parses Tavo's interpolation syntax: {{name}} references a variable, {{$name}} a
// dynamic value, and \{{ is a literal {{. Anything else between braces (spaces, an empty or invalid
// name) is ordinary text, so JSON or templating syntax in a body is not mistaken for a reference.
package template

import (
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Kind tells what a Part is.
type Kind int

const (
	Text Kind = iota
	Variable
	// Dynamic is a dynamic value such as {{$uuid}}; its Value is the name without the $.
	Dynamic
)

// Part is a piece of a parsed text: literal text, a variable name or a dynamic value name.
type Part struct {
	Kind  Kind
	Value string
	// Start and End are the byte offsets of the whole {{…}} in the source; zero for Text.
	Start, End int
}

// IsValidName reports whether name matches [A-Za-z_][A-Za-z0-9_.-]*. Dots are part of the name, not
// object paths.
func IsValidName(name string) bool {
	if name == "" || !isNameStart(name[0]) {
		return false
	}
	for i := 1; i < len(name); i++ {
		if !isNameChar(name[i]) {
			return false
		}
	}
	return true
}

// ContainsSyntax reports whether the text contains anything the resolver would change.
func ContainsSyntax(text string) bool { return strings.Contains(text, "{{") }

// Parse splits text into literal text, variable references and dynamic values.
func Parse(text string) []Part {
	if !ContainsSyntax(text) {
		if text == "" {
			return nil
		}
		return []Part{{Kind: Text, Value: text}}
	}
	var parts []Part
	var literal strings.Builder
	flush := func() {
		if literal.Len() > 0 {
			parts = append(parts, Part{Kind: Text, Value: literal.String()})
			literal.Reset()
		}
	}
	at := func(i int) byte {
		if i < len(text) {
			return text[i]
		}
		return 0
	}
	for i := 0; i < len(text); {
		c := text[i]
		if c == '\\' && at(i+1) == '{' && at(i+2) == '{' {
			literal.WriteString("{{")
			i += 3
			continue
		}
		if c == '{' && at(i+1) == '{' {
			// Read a name (optionally $-prefixed) and require }} right after it.
			j := i + 2
			dynamic := at(j) == '$'
			if dynamic {
				j++
			}
			nameStart := j
			if j < len(text) && isNameStart(text[j]) {
				j++
				for j < len(text) && isNameChar(text[j]) {
					j++
				}
				if at(j) == '}' && at(j+1) == '}' {
					flush()
					kind := Variable
					if dynamic {
						kind = Dynamic
					}
					parts = append(parts, Part{Kind: kind, Value: text[nameStart:j], Start: i, End: j + 2})
					i = j + 2
					continue
				}
			}
			// Not a reference: keep one brace and look again from the next one (handles {{{name}}}).
			literal.WriteByte('{')
			i++
			continue
		}
		literal.WriteByte(c)
		i++
	}
	flush()
	return parts
}

func isNameStart(c byte) bool { return c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c == '_' }

func isNameChar(c byte) bool { return isNameStart(c) || c >= '0' && c <= '9' || c == '.' || c == '-' }

// VariableName is a valid, unused variable name derived from a header, parameter or other label.
func VariableName(label string, taken map[string]bool) string {
	name := strings.Map(func(r rune) rune {
		if r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || strings.ContainsRune("_.-", r) {
			return r
		}
		return '_'
	}, strings.ToLower(label))
	if !IsValidName(name) {
		name = "_" + name
	}
	candidate := name
	for suffix := 2; taken[candidate]; suffix++ {
		candidate = name + "_" + strconv.Itoa(suffix)
	}
	return candidate
}

// SplitScheme splits "Bearer abc" so the authorization scheme stays visible around a reference.
func SplitScheme(value string) (scheme, rest string, ok bool) {
	scheme, rest, ok = strings.Cut(strings.TrimLeft(value, " "), " ")
	rest = strings.TrimLeft(rest, " ")
	if !ok || rest == "" || utf8.RuneCountInString(scheme) > 12 || strings.ContainsFunc(scheme, func(r rune) bool { return !unicode.IsLetter(r) }) {
		return "", value, false
	}
	return scheme, rest, true
}
