package interchange

import (
	"fmt"
	"strconv"
	"strings"
)

// Output trees for the foreign writers. Keys keep their order and the bytes are deterministic. A tree
// holds string, number, int, bool, nil, []any and obj.

type obj []field

type field struct {
	key   string
	value any
}

// number is a JSON number written exactly as given.
type number string

// list converts a typed slice for a tree.
func list[T any](items []T) []any {
	out := make([]any, len(items))
	for i, item := range items {
		out[i] = item
	}
	return out
}

// jsonText is pretty-printed JSON with two-space indentation and no trailing newline.
func jsonText(value any) string {
	var b strings.Builder
	writeJSON(&b, value, 0)
	return b.String()
}

func jsonFile(value any) []byte { return []byte(jsonText(value) + "\n") }

func writeJSON(b *strings.Builder, value any, indent int) {
	pad, closing := strings.Repeat("  ", indent+1), strings.Repeat("  ", indent)
	switch v := value.(type) {
	case string:
		b.WriteString(jsonString(v))
	case number:
		b.WriteString(string(v))
	case int:
		b.WriteString(strconv.Itoa(v))
	case bool:
		b.WriteString(strconv.FormatBool(v))
	case nil:
		b.WriteString("null")
	case []any:
		if len(v) == 0 {
			b.WriteString("[]")
			return
		}
		b.WriteString("[\n")
		for i, item := range v {
			b.WriteString(pad)
			writeJSON(b, item, indent+1)
			if i < len(v)-1 {
				b.WriteByte(',')
			}
			b.WriteByte('\n')
		}
		b.WriteString(closing + "]")
	case obj:
		if len(v) == 0 {
			b.WriteString("{}")
			return
		}
		b.WriteString("{\n")
		for i, member := range v {
			b.WriteString(pad + jsonString(member.key) + ": ")
			writeJSON(b, member.value, indent+1)
			if i < len(v)-1 {
				b.WriteByte(',')
			}
			b.WriteByte('\n')
		}
		b.WriteString(closing + "}")
	default:
		panic(fmt.Sprintf("unsupported value %T", value)) // Trees are built only by this package.
	}
}

// jsonString escapes quotes, backslashes and control characters, and U+2028/2029 so the text is also
// safe where JSON is embedded in JavaScript.
func jsonString(text string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, r := range text {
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
		case '\b':
			b.WriteString(`\b`)
		case '\f':
			b.WriteString(`\f`)
		default:
			if r < 0x20 || r == 0x2028 || r == 0x2029 {
				fmt.Fprintf(&b, `\u%04X`, r)
			} else {
				b.WriteRune(r)
			}
		}
	}
	b.WriteByte('"')
	return b.String()
}

// yamlFile is a block-style YAML document that uses only double-quoted strings, so nothing in a value
// can change the document's structure.
func yamlFile(value any) []byte {
	return []byte(strings.Join(yamlLines(value, 0), "\n") + "\n")
}

func isScalarOrEmpty(value any) bool {
	switch v := value.(type) {
	case []any:
		return len(v) == 0
	case obj:
		return len(v) == 0
	}
	return true
}

func yamlScalar(value any) string {
	switch v := value.(type) {
	case string:
		return yamlString(v)
	case []any:
		return "[]"
	case obj:
		return "{}"
	}
	return jsonText(value)
}

func yamlLines(value any, indent int) []string {
	pad := strings.Repeat("  ", indent)
	var lines []string
	switch v := value.(type) {
	case obj:
		for _, member := range v {
			if isScalarOrEmpty(member.value) {
				lines = append(lines, pad+yamlKey(member.key)+": "+yamlScalar(member.value))
			} else {
				lines = append(lines, pad+yamlKey(member.key)+":")
				lines = append(lines, yamlLines(member.value, indent+1)...)
			}
		}
	case []any:
		for _, item := range v {
			if isScalarOrEmpty(item) {
				lines = append(lines, pad+"- "+yamlScalar(item))
				continue
			}
			// The item's first line goes after the dash; the rest keep the item's own indentation.
			nested := yamlLines(item, indent+1)
			nested[0] = pad + "- " + nested[0][len(pad)+2:]
			lines = append(lines, nested...)
		}
	}
	if len(lines) == 0 {
		return []string{pad + yamlScalar(value)}
	}
	return lines
}

func yamlKey(key string) string {
	for i, r := range key {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r == '_' || i > 0 && r >= '0' && r <= '9') {
			return yamlString(key)
		}
	}
	if key == "" {
		return yamlString(key)
	}
	return key
}

// yamlString is a YAML 1.2 double-quoted scalar. Everything outside YAML's printable set, and every line
// break, is escaped, so a value is always one physical line and never folded.
func yamlString(text string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, r := range text {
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
			// Printable per YAML, excluding the line separators U+2028/2029 and the byte order mark.
			printable := r >= 0x20 && r <= 0x7E || r >= 0xA0 && r <= 0xD7FF || r >= 0xE000 && r <= 0xFFFD || r >= 0x10000
			switch {
			case printable && r != 0x2028 && r != 0x2029 && r != 0xFEFF:
				b.WriteRune(r)
			case r <= 0xFF:
				fmt.Fprintf(&b, `\x%02X`, r)
			default:
				fmt.Fprintf(&b, `\u%04X`, r)
			}
		}
	}
	b.WriteByte('"')
	return b.String()
}
