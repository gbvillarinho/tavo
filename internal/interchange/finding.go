// Package interchange imports and exports collections: Tavo, Bruno, Postman, Insomnia, OpenAPI, HAR,
// cURL and variable files (ADR 0008 and 0009). One implementation serves the app and the CLI. It never
// runs scripts or shell code, never fetches anything and never writes to what it reads.
package interchange

import (
	"slices"
	"strings"
	"sync"

	"golang.org/x/text/collate"
	"golang.org/x/text/language"

	"github.com/gbvillarinho/tavo/internal/model"
)

// Severity ranks a finding.
type Severity string

const (
	// Fatal blocks everything until it is fixed (unreadable, unsupported or ambiguous content).
	Fatal Severity = "fatal"
	// Security is a suspected or identified credential.
	Security Severity = "security"
	// Lossy is something the other side can't represent exactly; it needs explicit acceptance.
	Lossy Severity = "lossy"
	// Info is worth knowing; nothing to decide.
	Info Severity = "info"
)

func (s Severity) rank() int { return slices.Index([]Severity{Fatal, Security, Lossy, Info}, s) }

// EntityKind is what a finding is about.
type EntityKind string

const (
	KindCollection  EntityKind = "collection"
	KindFolder      EntityKind = "folder"
	KindRequest     EntityKind = "request"
	KindEnvironment EntityKind = "environment"
)

func (k EntityKind) rank() int {
	return slices.Index([]EntityKind{KindCollection, KindEnvironment, KindFolder, KindRequest}, k)
}

// Entity identifies the subject of a finding. Name is a safe label: build it with newEntity.
type Entity struct {
	Kind EntityKind `json:"kind"`
	ID   model.ID   `json:"id"`
	Name string     `json:"name"`
}

// newEntity labels an entity whose name looks like a credential by kind and id instead.
func newEntity(kind EntityKind, id model.ID, name string) Entity {
	if looksLikeCredential(name) {
		name = string(kind) + " " + id.String()[:8]
	}
	return Entity{kind, id, name}
}

func (e Entity) Label() string { return capitalized(string(e.Kind)) + " “" + e.Name + "”" }

func capitalized(s string) string {
	if s == "" {
		return s
	}
	return strings.ToUpper(s[:1]) + s[1:]
}

// Finding is one thing the user or the CLI must know before an import or export. It never holds a
// variable, header, query or body value.
type Finding struct {
	// Code is a stable identifier for scripts and tests, for example "credential-suspected".
	Code     string   `json:"code"`
	Severity Severity `json:"severity"`
	Entity   Entity   `json:"entity"`
	// Field says where in the entity, for example "header 2 “Authorization”". Names, never values.
	Field   string `json:"field,omitempty"`
	Message string `json:"message"`
	Remedy  string `json:"remedy,omitempty"`
}

// report collects the findings of one operation, once per code, entity and field.
type report struct {
	// format names the other side in messages.
	format   string
	findings []Finding
	seen     map[string]bool
}

func newReport(format string) *report { return &report{format: format, seen: map[string]bool{}} }

func (r *report) add(code string, severity Severity, entity Entity, field, message string, remedy ...string) {
	key := code + "|" + entity.ID.String() + "|" + field
	if r.seen[key] {
		return
	}
	r.seen[key] = true
	finding := Finding{Code: code, Severity: severity, Entity: entity, Field: field, Message: message}
	if len(remedy) > 0 {
		finding.Remedy = remedy[0]
	}
	r.findings = append(r.findings, finding)
}

// ordered sorts most severe first, then groups by entity (collection, environments, folders, requests),
// keeping the original order within one.
func ordered(findings []Finding) []Finding {
	out := slices.Clone(findings)
	slices.SortStableFunc(out, func(a, b Finding) int {
		if a.Severity != b.Severity {
			return a.Severity.rank() - b.Severity.rank()
		}
		if a.Entity.Kind != b.Entity.Kind {
			return a.Entity.Kind.rank() - b.Entity.Kind.rank()
		}
		if a.Entity.ID != b.Entity.ID {
			return naturalCompare(a.Entity.Name, b.Entity.Name)
		}
		return 0
	})
	return out
}

// A collator is not safe for concurrent use.
var collatorLock sync.Mutex

var natural = collate.New(language.Und, collate.Numeric, collate.IgnoreCase)

// naturalCompare orders names as file browsers do: ignoring case, with digit runs as numbers.
func naturalCompare(a, b string) int {
	collatorLock.Lock()
	defer collatorLock.Unlock()
	return natural.CompareString(a, b)
}
