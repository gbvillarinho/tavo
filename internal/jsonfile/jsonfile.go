// Package jsonfile writes and reads Tavo's canonical JSON files.
//
// The bytes match what the Swift app wrote with JSONEncoder [.prettyPrinted, .sortedKeys,
// .withoutEscapingSlashes] plus a trailing LF, so collections edited by either app produce no Git diff:
// two-space indentation, `"key" : value`, keys in byte order, empty containers as "[\n\n<indent>]",
// control characters as \u00xx (lowercase) except \b \t \n \f \r, and nothing else escaped (not "/",
// not U+2028). Golden tests pin these bytes.
package jsonfile

import (
	"bytes"
	"encoding/json"
	"fmt"
	"slices"
	"strconv"
	"strings"
)

// Object is a JSON object as this package reads and writes it.
type Object = map[string]any

// Marshal writes v in the canonical format, with a trailing LF. v is built from Object, []any,
// []Object, string, bool, int, int64, json.Number, nil and fmt.Stringer (written as a string, used
// for ids).
func Marshal(v any) ([]byte, error) {
	var buf bytes.Buffer
	if err := write(&buf, v, 0); err != nil {
		return nil, err
	}
	buf.WriteByte('\n')
	return buf.Bytes(), nil
}

func write(buf *bytes.Buffer, v any, depth int) error {
	switch v := v.(type) {
	case nil:
		buf.WriteString("null")
	case string:
		writeString(buf, v)
	case bool:
		buf.WriteString(strconv.FormatBool(v))
	case int:
		buf.WriteString(strconv.Itoa(v))
	case int64:
		buf.WriteString(strconv.FormatInt(v, 10))
	case json.Number:
		buf.WriteString(v.String())
	case fmt.Stringer:
		writeString(buf, v.String())
	case Object:
		keys := make([]string, 0, len(v))
		for k := range v {
			keys = append(keys, k)
		}
		slices.Sort(keys)
		buf.WriteByte('{')
		if len(keys) == 0 {
			buf.WriteString("\n\n")
			indent(buf, depth)
			buf.WriteByte('}')
			return nil
		}
		for i, k := range keys {
			if i > 0 {
				buf.WriteByte(',')
			}
			buf.WriteByte('\n')
			indent(buf, depth+1)
			writeString(buf, k)
			buf.WriteString(" : ")
			if err := write(buf, v[k], depth+1); err != nil {
				return err
			}
		}
		buf.WriteByte('\n')
		indent(buf, depth)
		buf.WriteByte('}')
	case []Object:
		items := make([]any, len(v))
		for i, o := range v {
			items[i] = o
		}
		return write(buf, items, depth)
	case []any:
		buf.WriteByte('[')
		if len(v) == 0 {
			buf.WriteString("\n\n")
			indent(buf, depth)
			buf.WriteByte(']')
			return nil
		}
		for i, item := range v {
			if i > 0 {
				buf.WriteByte(',')
			}
			buf.WriteByte('\n')
			indent(buf, depth+1)
			if err := write(buf, item, depth+1); err != nil {
				return err
			}
		}
		buf.WriteByte('\n')
		indent(buf, depth)
		buf.WriteByte(']')
	default:
		return fmt.Errorf("jsonfile: unsupported type %T", v)
	}
	return nil
}

func indent(buf *bytes.Buffer, depth int) {
	for range depth {
		buf.WriteString("  ")
	}
}

func writeString(buf *bytes.Buffer, s string) {
	const hexDigits = "0123456789abcdef"
	buf.WriteByte('"')
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch c {
		case '"':
			buf.WriteString(`\"`)
		case '\\':
			buf.WriteString(`\\`)
		case '\b':
			buf.WriteString(`\b`)
		case '\t':
			buf.WriteString(`\t`)
		case '\n':
			buf.WriteString(`\n`)
		case '\f':
			buf.WriteString(`\f`)
		case '\r':
			buf.WriteString(`\r`)
		default:
			if c < 0x20 {
				buf.WriteString(`\u00`)
				buf.WriteByte(hexDigits[c>>4])
				buf.WriteByte(hexDigits[c&0xf])
			} else {
				buf.WriteByte(c)
			}
		}
	}
	buf.WriteByte('"')
}

// Parse reads JSON keeping numbers exact (json.Number). Objects become Object and arrays []any.
func Parse(data []byte) (any, error) {
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		return nil, err
	}
	if _, err := dec.Token(); err == nil {
		return nil, fmt.Errorf("unexpected content after the JSON value")
	}
	return v, nil
}

// UnknownKeyPaths lists the key paths present in original but absent from known, which is what this
// version re-encodes after decoding it: content it would silently drop on the next save. A key whose
// value is null is not reported (decoding treats it as absent).
func UnknownKeyPaths(original, known any) []string {
	return unknownKeyPaths(original, known, "")
}

func unknownKeyPaths(original, known any, path string) []string {
	switch o := original.(type) {
	case Object:
		k, ok := known.(Object)
		if !ok {
			return nil
		}
		keys := make([]string, 0, len(o))
		for key := range o {
			keys = append(keys, key)
		}
		slices.Sort(keys)
		var result []string
		for _, key := range keys {
			keyPath := key
			if path != "" {
				keyPath = path + "." + key
			}
			knownValue, present := k[key]
			if !present {
				if o[key] != nil {
					result = append(result, keyPath)
				}
				continue
			}
			result = append(result, unknownKeyPaths(o[key], knownValue, keyPath)...)
		}
		return result
	case []any:
		k, ok := known.([]any)
		if !ok {
			return nil
		}
		var result []string
		for i := 0; i < len(o) && i < len(k); i++ {
			result = append(result, unknownKeyPaths(o[i], k[i], path+"["+strconv.Itoa(i)+"]")...)
		}
		return result
	}
	return nil
}

// Location formats a key path for error messages, as the Swift app did: ` at “http.query.[0]”`.
func Location(path []string) string {
	if len(path) == 0 {
		return ""
	}
	return " at “" + strings.Join(path, ".") + "”"
}
