package model

import (
	"fmt"
	"strings"
)

// Percent-encoding as the Swift app did it: valid %XX escapes are kept as typed, so a value is never
// encoded twice.

// EncodePathValue encodes what may not appear in a URL path, except "/".
func EncodePathValue(text string) string {
	return PercentEncode(text, "-._~!$&'()*+,;=:@/", true)
}

// EncodeQueryComponent encodes what a query name or value may not contain: "&" and "#" always, "="
// only in names.
func EncodeQueryComponent(text string, isName bool) string {
	if isName {
		return PercentEncode(text, "-._~!$'()*+,;:@/?", true)
	}
	return PercentEncode(text, "-._~!$'()*+,;=:@/?", true)
}

// PercentEncode encodes every byte that is neither an ASCII letter or digit nor in allowed.
func PercentEncode(text, allowed string, keepEscapes bool) string {
	var b strings.Builder
	for i := 0; i < len(text); i++ {
		c := text[i]
		switch {
		case keepEscapes && c == '%' && i+2 < len(text) && isHex(text[i+1]) && isHex(text[i+2]):
			b.WriteString(text[i : i+3])
			i += 2
		case c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || strings.IndexByte(allowed, c) >= 0:
			b.WriteByte(c)
		default:
			fmt.Fprintf(&b, "%%%02X", c)
		}
	}
	return b.String()
}

func isHex(c byte) bool {
	return c >= '0' && c <= '9' || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F'
}
