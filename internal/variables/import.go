package variables

import (
	"encoding/json"
	"fmt"
	"maps"
	"slices"
	"strconv"
	"strings"
	"unicode"

	"github.com/gbvillarinho/tavo/internal/jsonfile"
	"github.com/gbvillarinho/tavo/internal/model"
)

// Imported is a name/value pair read from a .env file or a JSON object, before the user chooses what
// to import.
type Imported struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

// LooksSecret reports a credential-like name; the import preview proposes the credential store for these.
func (i Imported) LooksSecret() bool { return model.IsSensitiveName(i.Name) }

// ParseImport reads a flat JSON object (string, number, boolean and null values) or .env text
// (NAME=value, optional export, # comments, single or double quotes). A name repeated in the input
// keeps its last value, as shells do.
func ParseImport(text string) ([]Imported, error) {
	text = strings.TrimPrefix(text, "\uFEFF")
	var found []Imported
	var err error
	if trimmed := strings.TrimSpace(text); strings.HasPrefix(trimmed, "{") {
		found, err = parseJSONVariables(trimmed)
	} else {
		found, err = parseEnv(text)
	}
	if err != nil {
		return nil, err
	}
	seen := map[string]int{}
	result := []Imported{}
	for _, v := range found {
		if i, ok := seen[v.Name]; ok {
			result[i].Value = v.Value
			continue
		}
		seen[v.Name] = len(result)
		result = append(result, v)
	}
	return result, nil
}

func parseJSONVariables(text string) ([]Imported, error) {
	parsed, err := jsonfile.Parse([]byte(text))
	object, ok := parsed.(jsonfile.Object)
	if err != nil || !ok {
		return nil, fmt.Errorf("The text is not a valid JSON object.")
	}
	var result []Imported
	for _, key := range slices.Sorted(maps.Keys(object)) {
		var value string
		switch v := object[key].(type) {
		case string:
			value = v
		case bool:
			value = strconv.FormatBool(v)
		case json.Number:
			value = numberText(v)
		case nil:
		default:
			return nil, fmt.Errorf("“%s” has a nested object or array; only flat name/value objects can be imported.", key)
		}
		result = append(result, Imported{key, value})
	}
	return result, nil
}

// numberText writes a number as the Swift app did (NSNumber's description): integers as written,
// 1.50 as 1.5, 1e3 as 1000.
func numberText(n json.Number) string {
	if !strings.ContainsAny(n.String(), ".eE") {
		return n.String()
	}
	f, err := n.Float64()
	if err != nil {
		return n.String()
	}
	if f > -1e16 && f < 1e16 {
		return strconv.FormatFloat(f, 'f', -1, 64)
	}
	return strconv.FormatFloat(f, 'g', -1, 64)
}

func parseEnv(text string) ([]Imported, error) {
	lines := strings.Split(strings.NewReplacer("\r\n", "\n", "\r", "\n", "\v", "\n", "\f", "\n", "\u0085", "\n", "\u2028", "\n", "\u2029", "\n").Replace(text), "\n")
	var result []Imported
	for i, raw := range lines {
		line := trimSpaces(raw)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if rest, ok := strings.CutPrefix(line, "export "); ok {
			line = trimSpaces(rest)
		}
		name, rest, ok := strings.Cut(line, "=")
		if !ok {
			return nil, fmt.Errorf("Line %d has no “=”: %s", i+1, line)
		}
		if name = trimSpaces(name); name == "" {
			return nil, fmt.Errorf("Line %d has no name.", i+1)
		}
		value, err := envValue(trimSpaces(rest), i+1)
		if err != nil {
			return nil, err
		}
		result = append(result, Imported{name, value})
	}
	return result, nil
}

// trimSpaces trims what Swift's .whitespaces does: tabs and space separators, not line breaks.
func trimSpaces(s string) string {
	return strings.TrimFunc(s, func(r rune) bool { return r == '\t' || unicode.Is(unicode.Zs, r) })
}

func envValue(text string, line int) (string, error) {
	if text == "" || text[0] != '"' && text[0] != '\'' {
		// Unquoted: an inline comment starts at " #".
		if before, _, ok := strings.Cut(text, " #"); ok {
			return trimSpaces(before), nil
		}
		return text, nil
	}
	quote := rune(text[0])
	var result strings.Builder
	escaped := false
	for _, r := range text[1:] {
		switch {
		case escaped:
			switch r {
			case 'n':
				result.WriteByte('\n')
			case 't':
				result.WriteByte('\t')
			case 'r':
				result.WriteByte('\r')
			default:
				result.WriteRune(r)
			}
			escaped = false
		case r == '\\' && quote == '"':
			escaped = true
		case r == quote:
			return result.String(), nil
		default:
			result.WriteRune(r)
		}
	}
	return "", fmt.Errorf("Line %d has an unclosed quote.", line)
}
