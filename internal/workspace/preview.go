package workspace

import (
	"strconv"
	"unicode/utf8"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/transport"
	"github.com/gbvillarinho/tavo/internal/variables"
)

// PreviewLimit is how much of a response body is shown.
const PreviewLimit = 2 << 20

// BodyPreview is a response body as text.
type BodyPreview struct {
	Text string `json:"text"`
	Note string `json:"note,omitempty"`
	// JSON: Text is pretty-printed JSON, to highlight.
	JSON bool `json:"json,omitempty"`
}

// PreviewBody decodes and, when pretty, formats a body.
func PreviewBody(body []byte, pretty bool) BodyPreview {
	switch {
	case len(body) == 0:
		return BodyPreview{Note: "Empty body."}
	case len(body) > PreviewLimit:
		return BodyPreview{Text: string([]rune(string(body[:PreviewLimit]))), Note: "Showing the first 2 MB of " + transport.FormatByteCount(int64(len(body))) + ", unformatted."}
	case !utf8.Valid(body):
		return BodyPreview{Note: "The body is not UTF-8 text (" + strconv.Itoa(len(body)) + " bytes); it can't be shown here yet."}
	}
	if pretty {
		if formatted, ok := transport.PrettyJSON(body); ok {
			return BodyPreview{Text: formatted, JSON: true}
		}
		return BodyPreview{Text: string(body), Note: "Not JSON; shown as received."}
	}
	return BodyPreview{Text: string(body)}
}

// Header is a header as the response views show it. Values that usually carry credentials are masked until
// the user reveals that row, so they are not exposed to anyone who can see the screen.
type Header struct {
	Name  string `json:"name"`
	Value string `json:"value"`
	// Sensitive values are masked unless revealed.
	Sensitive bool `json:"sensitive,omitempty"`
}

func header(name, value string) Header {
	return Header{Name: name, Value: value, Sensitive: model.IsSensitiveName(name) && value != ""}
}

// Display is the value as the table shows it.
func (h Header) Display(revealed bool) string {
	if h.Sensitive && !revealed {
		return variables.Mask
	}
	return h.Value
}
