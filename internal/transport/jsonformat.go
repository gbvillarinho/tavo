package transport

import (
	"bytes"
	"encoding/json"
	"strings"
	"unicode/utf8"
)

// PrettyJSON re-indents valid JSON with two spaces. It works on the text itself, so key order, number
// spelling and string escapes stay exactly as received. It reports false for invalid JSON.
func PrettyJSON(data []byte) (string, bool) {
	data = bytes.TrimPrefix(data, []byte("\xef\xbb\xbf"))
	if !utf8.Valid(data) || !json.Valid(data) {
		return "", false
	}
	var out strings.Builder
	out.Grow(len(data) + len(data)/4)
	depth, inString, escaped := 0, false, false
	newline := func() {
		out.WriteByte('\n')
		for range depth {
			out.WriteString("  ")
		}
	}
	space := func(b byte) bool { return b == ' ' || b == '\t' || b == '\n' || b == '\r' }
	for i := 0; i < len(data); i++ {
		b := data[i]
		if inString {
			out.WriteByte(b)
			switch {
			case escaped:
				escaped = false
			case b == '\\':
				escaped = true
			case b == '"':
				inString = false
			}
			continue
		}
		switch {
		case b == '"':
			inString = true
			out.WriteByte(b)
		case b == '{' || b == '[':
			out.WriteByte(b)
			// Keep empty containers on one line.
			next := i + 1
			for next < len(data) && space(data[next]) {
				next++
			}
			if next < len(data) && data[next] == b+2 { // '{'+2 == '}', '['+2 == ']'
				out.WriteByte(data[next])
				i = next
			} else {
				depth++
				newline()
			}
		case b == '}' || b == ']':
			depth--
			newline()
			out.WriteByte(b)
		case b == ',':
			out.WriteByte(b)
			newline()
		case b == ':':
			out.WriteString(": ")
		case space(b):
		default:
			out.WriteByte(b)
		}
	}
	return out.String(), true
}
