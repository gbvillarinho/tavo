package main

import (
	"fmt"
	"io"
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/interchange"
	"github.com/gbvillarinho/tavo/internal/jsonfile"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
)

// What tavo import and tavo export report alike.

func printFindings(w io.Writer, findings, blockers []interchange.Finding, allowLossy, redacted bool) {
	for _, f := range findings {
		label := "note"
		switch f.Severity {
		case interchange.Fatal:
			label = "error"
		case interchange.Security:
			label = "security"
			if redacted {
				label = "redacted"
			}
		case interchange.Lossy:
			label = "lossy"
			if allowLossy {
				label = "accepted"
			}
		}
		line := label + ": " + f.Entity.Label()
		if f.Field != "" {
			line += ", " + f.Field
		}
		line += ": " + f.Message
		if f.Remedy != "" && slices.Contains(blockers, f) {
			line += " " + f.Remedy
		}
		fmt.Fprintln(w, line)
	}
}

// jsonFindings are the findings of the stable machine-readable report (--report json).
func jsonFindings(findings, blockers []interchange.Finding, ids bool) []any {
	out := []any{}
	for _, f := range findings {
		entity := jsonfile.Object{"kind": string(f.Entity.Kind), "name": f.Entity.Name}
		if ids {
			entity["id"] = f.Entity.ID
		}
		finding := jsonfile.Object{"code": f.Code, "severity": string(f.Severity), "blocking": slices.Contains(blockers, f),
			"entity": entity, "message": f.Message}
		if f.Field != "" {
			finding["field"] = f.Field
		}
		if f.Remedy != "" {
			finding["remedy"] = f.Remedy
		}
		out = append(out, finding)
	}
	return out
}

func writeJSON(w io.Writer, document jsonfile.Object) {
	data, err := jsonfile.Marshal(document)
	if err != nil {
		panic(err) // the report holds only strings, numbers and booleans
	}
	w.Write(data)
}

func plural(count int, noun string) string {
	if count == 1 {
		return "1 " + noun
	}
	return fmt.Sprintf("%d %ss", count, noun)
}

// environmentIDs resolves selectors that are each an environment's id, or a name no other one has.
func environmentIDs(selectors []string, environments []storage.EnvironmentEntry) ([]model.ID, error) {
	var out []model.ID
	for _, selector := range selectors {
		entry, err := findEnvironment(selector, environments)
		if err != nil {
			return nil, err
		}
		out = append(out, entry.ID())
	}
	return out, nil
}

func findEnvironment(selector string, environments []storage.EnvironmentEntry) (storage.EnvironmentEntry, error) {
	var matches []storage.EnvironmentEntry
	var names []string
	for _, e := range environments {
		if strings.EqualFold(e.ID().String(), selector) {
			return e, nil
		}
		if e.Document.Name == selector {
			matches = append(matches, e)
		}
		names = append(names, "“"+e.Document.Name+"”")
	}
	switch {
	case len(matches) == 0:
		available := strings.Join(names, ", ")
		if available == "" {
			available = "none"
		}
		return storage.EnvironmentEntry{}, usage("No environment named or with id “%s”. Available: %s.", selector, available)
	case len(matches) > 1:
		return storage.EnvironmentEntry{}, usage("More than one environment is named “%s”. Use its id instead.", selector)
	}
	return matches[0], nil
}
