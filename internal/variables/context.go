// Package variables resolves request templates against a frozen set of variable definitions.
package variables

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/template"
)

const MaxDepth = 32
const MaxExpandedBytes = 1 << 20
const Mask = "••••••••"

type SourceKind string

const (
	SourceTemporary   SourceKind = "temporary"
	SourceEnvironment SourceKind = "environment"
	SourceCollection  SourceKind = "collection"
	SourceGlobal      SourceKind = "global"
)

type Source struct {
	Kind SourceKind
	Name string
}

func (s Source) String() string {
	switch s.Kind {
	case SourceTemporary:
		return "Temporary"
	case SourceEnvironment:
		return "Environment “" + s.Name + "”"
	case SourceCollection:
		return "Collection"
	case SourceGlobal:
		return "Global"
	}
	return string(s.Kind)
}

type ValueKind uint8

const (
	TextValue ValueKind = iota
	SecretTextValue
	SecretReferenceValue
)

type ProblemKind string

const (
	Undefined          ProblemKind = "undefined"
	Disabled           ProblemKind = "disabled"
	SecretMissing      ProblemKind = "secretMissing"
	SecretUnavailable  ProblemKind = "secretUnavailable"
	Cycle              ProblemKind = "cycle"
	TooDeep            ProblemKind = "tooDeep"
	TooLarge           ProblemKind = "tooLarge"
	UnknownDynamic     ProblemKind = "unknownDynamic"
	EnvironmentMissing ProblemKind = "environmentMissing"
)

type SecretOwner string

const (
	OwnerCollection SecretOwner = "collection"
	OwnerGlobal     SecretOwner = "global"
)

type SecretRef struct {
	Owner   SecretOwner
	Binding model.ID
}

type Definition struct {
	Name, Value            string
	ValueKind              ValueKind
	Enabled, LocalOverride bool
	Source                 Source
	BindingID              model.ID
}

type SecretLookup struct {
	Value           string
	Hidden, Missing bool
	Err             error
}

type Problem struct {
	Kind         ProblemKind
	Name, Detail string
	Cycle        []string
	Source       Source
}

type DynamicValues struct{ UUID, Timestamp, ISOTimestamp string }

// NewDynamicValues freezes values for one execution.
func NewDynamicValues(now time.Time, id model.ID) DynamicValues {
	return DynamicValues{UUID: strings.ToLower(id.String()), Timestamp: strconv.FormatInt(now.Unix(), 10), ISOTimestamp: now.UTC().Format("2006-01-02T15:04:05Z")}
}

type Context struct {
	Definitions []Definition
	Dynamic     *DynamicValues
	Problems    []Problem
	Environment *model.EnvironmentDocument
}

type Resolution struct {
	Text, Display  string
	ContainsSecret bool
	Problems       []Problem
	References     []string
}

// Assemble preserves file order within each scope, from highest to lowest precedence.
func Assemble(collection *storage.Snapshot, environmentID *model.ID, overrides map[model.ID]string, globals []model.VariableBinding, temporary []Definition, dynamic *DynamicValues) Context {
	c := Context{Definitions: slices.Clone(temporary), Dynamic: dynamic}
	add := func(bindings []model.VariableBinding, source Source, owner string) {
		for _, b := range bindings {
			d := Definition{Name: b.Name, Value: b.Value, Enabled: b.Enabled, Source: source, BindingID: b.ID}
			if b.Secret {
				d.ValueKind = SecretReferenceValue
			}
			if !b.Secret && owner == "collection" {
				if v, ok := overrides[b.ID]; ok {
					d.Value = v
					d.LocalOverride = true
				}
			}
			c.Definitions = append(c.Definitions, d)
		}
	}
	if environmentID != nil {
		if collection != nil {
			for _, e := range collection.Environments {
				if e.Document.ID == *environmentID {
					env := e.Document
					c.Environment = &env
					add(env.Variables, Source{Kind: SourceEnvironment, Name: env.Name}, "collection")
					break
				}
			}
		}
		if c.Environment == nil {
			c.Problems = append(c.Problems, Problem{Kind: EnvironmentMissing})
		}
	}
	if collection != nil {
		add(collection.Manifest.Variables, Source{Kind: SourceCollection}, "collection")
	}
	add(globals, Source{Kind: SourceGlobal}, "global")
	return c
}

type expansion struct {
	real, display string
	secret        bool
}

type cached struct {
	value expansion
	ok    bool
}

type resolver struct {
	context       Context
	lookup        func(SecretRef) SecretLookup
	cache         map[string]cached
	stack         []string
	problems      []Problem
	references    []string
	secretDisplay func(string) string
	secretValues  map[string]struct{}
}

func (c Context) Resolve(text string, lookup func(SecretRef) SecretLookup) Resolution {
	r := newResolver(c, lookup, nil)
	v := r.expand(text)
	return Resolution{Text: v.real, Display: v.display, ContainsSecret: v.secret, Problems: append(slices.Clone(c.Problems), r.problems...), References: r.references}
}

func newResolver(c Context, lookup func(SecretRef) SecretLookup, display func(string) string) resolver {
	if display == nil {
		display = func(string) string { return Mask }
	}
	return resolver{context: c, lookup: lookup, cache: make(map[string]cached), secretDisplay: display, secretValues: make(map[string]struct{})}
}

func (r *resolver) record(p Problem) {
	for _, existing := range r.problems {
		if existing.Kind == p.Kind && existing.Name == p.Name && existing.Detail == p.Detail && existing.Source == p.Source && slices.Equal(existing.Cycle, p.Cycle) {
			return
		}
	}
	r.problems = append(r.problems, p)
}

type piece struct {
	literal bool
	expansion
}

func (r *resolver) pieces(text string) []piece {
	var pieces []piece
	for _, part := range template.Parse(text) {
		v := expansion{real: part.Value, display: part.Value}
		if part.Kind != template.Text {
			name := part.Value
			if part.Kind == template.Dynamic {
				name = "$" + name
			}
			if len(r.stack) == 0 && !slices.Contains(r.references, name) {
				r.references = append(r.references, name)
			}
			token := "{{" + name + "}}"
			v = expansion{real: token, display: token}
			if part.Kind == template.Dynamic {
				if part.Value != "uuid" && part.Value != "timestamp" && part.Value != "isoTimestamp" {
					r.record(Problem{Kind: UnknownDynamic, Name: part.Value})
				} else if d := r.context.Dynamic; d != nil {
					switch part.Value {
					case "uuid":
						v.real = d.UUID
					case "timestamp":
						v.real = d.Timestamp
					case "isoTimestamp":
						v.real = d.ISOTimestamp
					}
					v.display = v.real
				}
			} else if result, ok := r.value(name); ok {
				v = result
			}
		}
		pieces = append(pieces, piece{literal: part.Kind == template.Text, expansion: v})
	}
	return pieces
}

func (r *resolver) expand(text string) expansion {
	var real, display strings.Builder
	var secret bool
	for _, p := range r.pieces(text) {
		real.WriteString(p.real)
		display.WriteString(p.display)
		secret = secret || p.secret
	}
	return expansion{real.String(), display.String(), secret}
}

func (r *resolver) value(name string) (expansion, bool) {
	if c, ok := r.cache[name]; ok {
		return c.value, c.ok
	}
	if i := slices.Index(r.stack, name); i >= 0 {
		cycle := append(slices.Clone(r.stack[i:]), name)
		r.record(Problem{Kind: Cycle, Name: name, Cycle: cycle})
		return expansion{}, false
	}
	if len(r.stack) >= MaxDepth {
		r.record(Problem{Kind: TooDeep, Name: name})
		return expansion{}, false
	}
	var selected *Definition
	found := false
	for i := range r.context.Definitions {
		d := &r.context.Definitions[i]
		if d.Name == name {
			found = true
			if d.Enabled {
				selected = d
				break
			}
		}
	}
	if selected == nil {
		kind := Undefined
		if found {
			kind = Disabled
		}
		r.record(Problem{Kind: kind, Name: name})
		r.cache[name] = cached{}
		return expansion{}, false
	}
	var v expansion
	ok := true
	if selected.ValueKind != TextValue {
		if selected.ValueKind == SecretTextValue {
			v = expansion{selected.Value, r.secretDisplay(name), true}
			if selected.Value != "" {
				r.secretValues[selected.Value] = struct{}{}
			}
		} else {
			owner := OwnerCollection
			if selected.Source.Kind == SourceGlobal {
				owner = OwnerGlobal
			}
			lookup := SecretLookup{Missing: true}
			if r.lookup != nil {
				lookup = r.lookup(SecretRef{Owner: owner, Binding: selected.BindingID})
			}
			switch {
			case lookup.Err != nil:
				r.record(Problem{Kind: SecretUnavailable, Name: name, Detail: lookup.Err.Error()})
				ok = false
			case lookup.Missing:
				r.record(Problem{Kind: SecretMissing, Name: name, Source: selected.Source})
				ok = false
			case lookup.Hidden:
				v = expansion{Mask, r.secretDisplay(name), true}
			default:
				v = expansion{lookup.Value, r.secretDisplay(name), true}
				if lookup.Value != "" {
					r.secretValues[lookup.Value] = struct{}{}
				}
			}
		}
	} else {
		r.stack = append(r.stack, name)
		v = r.expand(selected.Value)
		r.stack = r.stack[:len(r.stack)-1]
		if len(v.real) > MaxExpandedBytes {
			r.record(Problem{Kind: TooLarge, Name: name})
			ok = false
		}
	}
	r.cache[name] = cached{v, ok}
	return v, ok
}

func (p Problem) Error() string {
	token := "{{" + p.Name + "}}"
	switch p.Kind {
	case Undefined:
		return token + " is not defined in the selected environment, the collection or the global variables."
	case Disabled:
		return token + " is defined but disabled."
	case SecretMissing:
		return token + " is a secret (" + strings.ToLower(p.Source.String()) + ") with no value on this Mac."
	case SecretUnavailable:
		return token + " could not be read from the Keychain: " + p.Detail
	case Cycle:
		names := make([]string, len(p.Cycle))
		for i, name := range p.Cycle {
			names[i] = "{{" + name + "}}"
		}
		return "Variables refer to each other in a loop: " + strings.Join(names, " → ") + "."
	case TooDeep:
		return fmt.Sprintf("%s nests more than %d levels of variables.", token, MaxDepth)
	case TooLarge:
		return token + " expands to more than 1 MiB."
	case UnknownDynamic:
		return "{{$" + p.Name + "}} is not a dynamic value. Use {{$uuid}}, {{$timestamp}} or {{$isoTimestamp}}."
	case EnvironmentMissing:
		return "The selected environment no longer exists. Choose another environment."
	}
	return string(p.Kind)
}
