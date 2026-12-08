package interchange

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"regexp"
	"strconv"
	"strings"
	"unicode"

	"go.yaml.in/yaml/v3"
)

// byteOrderMark may start an imported text file.
var byteOrderMark = string(rune(0xFEFF))

// node is a parsed JSON or YAML value from an imported file. Key order is kept, because it carries
// meaning in several formats. Everything in it is untrusted: accessors work on a nil node (an absent
// member) and report false when the shape is not what the caller expects.
type node struct {
	kind nodeKind
	// text is a string's content, or a number exactly as written, so 1.10 stays 1.10.
	text    string
	boolean bool
	items   []*node
	members []member
}

type member struct {
	key   string
	value *node
}

type nodeKind uint8

const (
	nullNode nodeKind = iota
	stringNode
	numberNode
	boolNode
	arrayNode
	objectNode
)

// get is the first member named key of an object, nil when absent.
func (n *node) get(key string) *node {
	if n == nil {
		return nil
	}
	for _, m := range n.members {
		if m.key == key {
			return m.value
		}
	}
	return nil
}

func (n *node) has(key string) bool { return n.get(key) != nil }

// str is the content of a string.
func (n *node) str() (string, bool) {
	if n == nil || n.kind != stringNode {
		return "", false
	}
	return n.text, true
}

// asString is str, empty for anything else.
func (n *node) asString() string {
	s, _ := n.str()
	return s
}

// scalar is a string, number or boolean as text (Postman and Insomnia write values of any type).
func (n *node) scalar() (string, bool) {
	if n == nil {
		return "", false
	}
	switch n.kind {
	case stringNode, numberNode:
		return n.text, true
	case boolNode:
		return strconv.FormatBool(n.boolean), true
	}
	return "", false
}

// textOr is scalar with a fallback.
func (n *node) textOr(fallback string) string {
	if s, ok := n.scalar(); ok {
		return s
	}
	return fallback
}

// scalarText is scalar, empty for anything else.
func (n *node) scalarText() string { return n.textOr("") }

// truth is a boolean, or the strings "true" and "false".
func (n *node) truth() (value, ok bool) {
	switch {
	case n == nil:
	case n.kind == boolNode:
		return n.boolean, true
	case n.kind == stringNode && (n.text == "true" || n.text == "false"):
		return n.text == "true", true
	}
	return false, false
}

func (n *node) isTrue() bool { v, _ := n.truth(); return v }

func (n *node) integer() (int, bool) {
	if n == nil || n.kind != numberNode && n.kind != stringNode {
		return 0, false
	}
	if i, err := strconv.Atoi(n.text); err == nil {
		return i, true
	}
	f, err := strconv.ParseFloat(n.text, 64)
	if err != nil || math.IsNaN(f) || math.Abs(f) > 1<<53 {
		return 0, false
	}
	return int(math.Round(f)), true
}

func (n *node) float() float64 {
	f, _ := strconv.ParseFloat(n.scalarText(), 64)
	return f
}

func (n *node) array() []*node {
	if n == nil {
		return nil
	}
	return n.items
}

func (n *node) isArray() bool  { return n != nil && n.kind == arrayNode }
func (n *node) isObject() bool { return n != nil && n.kind == objectNode }

func (n *node) fields() []member {
	if n == nil {
		return nil
	}
	return n.members
}

// scalars are the text of an array's scalar items.
func (n *node) scalars() []string {
	var out []string
	for _, item := range n.array() {
		if s, ok := item.scalar(); ok {
			out = append(out, s)
		}
	}
	return out
}

func (n *node) tree() any {
	if n == nil {
		return nil
	}
	switch n.kind {
	case stringNode:
		return n.text
	case numberNode:
		return number(n.text)
	case boolNode:
		return n.boolean
	case arrayNode:
		out := make([]any, len(n.items))
		for i, item := range n.items {
			out[i] = item.tree()
		}
		return out
	case objectNode:
		out := obj{}
		for _, m := range n.members {
			out = append(out, field{m.key, m.value.tree()})
		}
		return out
	}
	return nil
}

// json is the value as JSON text (an example body, GraphQL variables); empty for an absent one.
func (n *node) json() string {
	if n == nil {
		return ""
	}
	return jsonText(n.tree())
}

// maximumNesting is the depth allowed in imported documents; deeper input is refused.
const maximumNesting = 128

// parseDocument reads JSON or, failing that, the YAML subset API tools write.
func parseDocument(text string) (*node, error) {
	trimmed := strings.TrimLeftFunc(text, func(r rune) bool { return r == 0xFEFF || unicode.IsSpace(r) })
	if strings.HasPrefix(trimmed, "{") || strings.HasPrefix(trimmed, "[") {
		value, err := parseJSON(text)
		if err != nil {
			// A YAML flow document can start with a brace too; report the JSON error if YAML fails as well.
			if value, yamlErr := parseYAML(text); yamlErr == nil {
				return value, nil
			}
			return nil, err
		}
		return value, nil
	}
	return parseYAML(text)
}

func parseJSON(text string) (*node, error) {
	data := []byte(strings.TrimPrefix(text, byteOrderMark))
	failure := func(message string, offset int64) error {
		line := bytes.Count(data[:min(int(offset), len(data))], []byte("\n")) + 1
		return malformed(fmt.Sprintf("%s (JSON line %d).", message, line))
	}
	var raw json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		offset := int64(len(data))
		if syntax, ok := errors.AsType[*json.SyntaxError](err); ok {
			offset = syntax.Offset
		}
		return nil, failure(capitalized(err.Error()), offset)
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	var read func(depth int) (*node, error)
	read = func(depth int) (*node, error) {
		if depth >= maximumNesting {
			return nil, failure("The document is nested too deeply", decoder.InputOffset())
		}
		token, err := decoder.Token()
		if err != nil {
			return nil, failure("Unexpected end of the document", decoder.InputOffset())
		}
		switch v := token.(type) {
		case string:
			return &node{kind: stringNode, text: v}, nil
		case json.Number:
			return &node{kind: numberNode, text: v.String()}, nil
		case bool:
			return &node{kind: boolNode, boolean: v}, nil
		case json.Delim:
			out := &node{kind: arrayNode}
			if v == '{' {
				out.kind = objectNode
			}
			for decoder.More() {
				key := ""
				if v == '{' {
					token, err := decoder.Token()
					if err != nil {
						return nil, failure("Expected a quoted key", decoder.InputOffset())
					}
					key, _ = token.(string)
				}
				child, err := read(depth + 1)
				if err != nil {
					return nil, err
				}
				if v == '{' {
					out.members = append(out.members, member{key, child})
				} else {
					out.items = append(out.items, child)
				}
			}
			if _, err := decoder.Token(); err != nil {
				return nil, failure("Unexpected end of the document", decoder.InputOffset())
			}
			return out, nil
		}
		return &node{kind: nullNode}, nil
	}
	return read(0)
}

var (
	yamlInteger = regexp.MustCompile(`^[-+]?[0-9]+$`)
	yamlFloat   = regexp.MustCompile(`^[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?$`)
)

// plainScalar resolves an unquoted scalar with the YAML 1.2 core schema: "yes" stays a string, and so do
// the other forms (hexadecimal, dates, .inf) that JSON can't write.
func plainScalar(text string) *node {
	switch text {
	case "", "~", "null", "Null", "NULL":
		return &node{kind: nullNode}
	case "true", "True", "TRUE":
		return &node{kind: boolNode, boolean: true}
	case "false", "False", "FALSE":
		return &node{kind: boolNode}
	}
	if yamlInteger.MatchString(text) || yamlFloat.MatchString(text) {
		return &node{kind: numberNode, text: strings.TrimPrefix(text, "+")}
	}
	return &node{kind: stringNode, text: text}
}

// parseYAML reads one document. Anchors, aliases, tags, complex or repeated keys, directives and several
// documents are refused rather than misread or expanded.
func parseYAML(text string) (*node, error) {
	text = strings.TrimPrefix(text, byteOrderMark)
	for line := range strings.Lines(text) {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(line, "%") {
			return nil, malformed("YAML directives are not supported.")
		}
		if trimmed != "" && !strings.HasPrefix(trimmed, "#") {
			break
		}
	}
	decoder := yaml.NewDecoder(strings.NewReader(text))
	var document yaml.Node
	if err := decoder.Decode(&document); err != nil {
		if errors.Is(err, io.EOF) {
			return &node{kind: nullNode}, nil
		}
		return nil, yamlFailure(err)
	}
	var next yaml.Node
	if err := decoder.Decode(&next); !errors.Is(err, io.EOF) {
		if err != nil {
			return nil, yamlFailure(err)
		}
		return nil, malformed("Files with several YAML documents are not supported.")
	}

	var convert func(n *yaml.Node, depth int) (*node, error)
	convert = func(n *yaml.Node, depth int) (*node, error) {
		refuse := func(message string) error { return malformed(fmt.Sprintf("%s (YAML line %d).", message, n.Line)) }
		switch {
		case n.Kind == yaml.AliasNode || n.Anchor != "":
			return nil, refuse("YAML anchors and aliases are not supported")
		case n.Style&yaml.TaggedStyle != 0:
			return nil, refuse("YAML tags are not supported")
		case depth > maximumNesting:
			return nil, refuse("The document is nested too deeply")
		}
		switch n.Kind {
		case yaml.DocumentNode:
			if len(n.Content) == 0 {
				return &node{kind: nullNode}, nil
			}
			return convert(n.Content[0], depth)
		case yaml.ScalarNode:
			if n.Style&(yaml.DoubleQuotedStyle|yaml.SingleQuotedStyle|yaml.LiteralStyle|yaml.FoldedStyle) != 0 {
				return &node{kind: stringNode, text: n.Value}, nil
			}
			return plainScalar(n.Value), nil
		case yaml.SequenceNode:
			out := &node{kind: arrayNode}
			for _, item := range n.Content {
				child, err := convert(item, depth+1)
				if err != nil {
					return nil, err
				}
				out.items = append(out.items, child)
			}
			return out, nil
		case yaml.MappingNode:
			out := &node{kind: objectNode}
			seen := map[string]bool{}
			for i := 0; i+1 < len(n.Content); i += 2 {
				key := n.Content[i]
				if key.Kind != yaml.ScalarNode || key.Anchor != "" || key.Style&yaml.TaggedStyle != 0 {
					return nil, refuse("Complex YAML keys, anchors and tags are not supported")
				}
				if seen[key.Value] {
					return nil, malformed(fmt.Sprintf("The key “%s” appears twice (YAML line %d).", key.Value, key.Line))
				}
				seen[key.Value] = true
				child, err := convert(n.Content[i+1], depth+1)
				if err != nil {
					return nil, err
				}
				out.members = append(out.members, member{key.Value, child})
			}
			return out, nil
		}
		return nil, refuse("Unsupported YAML")
	}
	return convert(&document, 0)
}

func yamlFailure(err error) error {
	message := strings.TrimPrefix(err.Error(), "yaml: ")
	if rest, ok := strings.CutPrefix(message, "line "); ok {
		if line, text, ok := strings.Cut(rest, ": "); ok {
			return malformed(fmt.Sprintf("%s (YAML line %s).", capitalized(text), line))
		}
	}
	return malformed(capitalized(message) + ".")
}
