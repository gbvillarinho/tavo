package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"path/filepath"
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/interchange"
	"github.com/gbvillarinho/tavo/internal/jsonfile"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
)

// tavo export uses the same selection, privacy review, mappings and publication as the app (ADR 0008). It
// reads only the collection's shared files: no credential store, local overrides, globals or network.
var exportCommand = command{
	name:    "export",
	summary: "Export a collection, folder, request or environments to Tavo, Bruno, Postman, Insomnia or cURL.",
	discussion: "Exports the saved files. The whole collection is exported unless --folder, --request or --env selects\n" +
		"part of it. Lossy output and suspected credentials are refused unless --allow-lossy or --redact accepts\n" +
		"them; neither bypasses a fatal finding. Exit codes: 0 exported (or --check passed), 1 destination or\n" +
		"write failure, 2 usage error or an unaccepted finding, 3 unreadable or inconsistent collection,\n" +
		"130 interrupted before anything was published.",
	arguments: "--collection <path> (--output <path> | --check) [options]",
	setup: func(flags *flag.FlagSet) func(context.Context, []string, streams) error {
		var e export
		e.collection = optional(flags, "collection", "Path to the collection directory (`path`).")
		e.folder = optional(flags, "folder", "Export this folder (its `id`) with its ancestors as context.")
		e.request = optional(flags, "request", "Export this request (its `id`) with its ancestors as context.")
		e.environments = list(flags, "env", "Export only this environment, by `name-or-id`. Repeatable. With --format curl --resolve-shared: the\nenvironment whose values to use.")
		e.include = list(flags, "include-env", "Environments to include with a collection, folder or request: `all|none|name-or-id` (repeatable).\nDefault: all for a collection, none otherwise.")
		flags.StringVar(&e.format, "format", "tavo", "Destination `format`: tavo, bruno, postman, insomnia or curl.")
		e.output = optional(flags, "output", "Where to write the export: a new file or folder (`path`). Not used with --format curl or --check.")
		flags.BoolVar(&e.check, "check", false, "Review the export and report findings without writing anything.")
		flags.StringVar(&e.report, "report", "text", "How to report findings, `text|json`: text on standard error, or json (on standard output unless it\ncarries the command).")
		flags.BoolVar(&e.allowLossy, "allow-lossy", false, "Accept differences the destination can't represent exactly.")
		flags.BoolVar(&e.redact, "redact", false, "Export a redacted copy, without values that look like credentials.")
		flags.BoolVar(&e.replace, "replace", false, "Replace an existing file at --output (never a folder).")
		flags.BoolVar(&e.resolveShared, "resolve-shared", false, "cURL: substitute shared literal values from the collection and --env (secrets stay placeholders).")
		return e.run
	},
}

type export struct {
	collection, folder, request, output **string
	environments, include               *[]string
	format, report                      string
	check, allowLossy, redact, replace  bool
	resolveShared                       bool
}

func (e *export) validate() error {
	if *e.collection == nil {
		return usage("--collection is required.")
	}
	if !slices.Contains([]string{"tavo", "bruno", "postman", "insomnia", "curl"}, e.format) {
		return usage("--format is tavo, bruno, postman, insomnia or curl, not “%s”.", e.format)
	}
	if e.report != "text" && e.report != "json" {
		return usage("--report is text or json, not “%s”.", e.report)
	}
	curl := e.format == "curl"
	selectors := 0
	for _, selected := range []bool{*e.folder != nil, *e.request != nil, len(*e.environments) > 0 && !(curl && *e.request != nil)} {
		if selected {
			selectors++
		}
	}
	switch {
	case selectors > 1:
		return usage("--folder, --request and --env select different things; use one of them.")
	case curl && *e.request == nil:
		return usage("--format curl needs --request.")
	case curl && *e.output != nil:
		return usage("--format curl writes the command to standard output; --output isn't used.")
	case curl && len(*e.environments) > 1:
		return usage("--format curl takes at most one --env.")
	case curl && len(*e.environments) > 0 && !e.resolveShared:
		return usage("--env with --format curl needs --resolve-shared.")
	case !curl && e.resolveShared:
		return usage("--resolve-shared applies only to --format curl.")
	case !curl && len(*e.include) > 0 && len(*e.environments) > 0:
		return usage("--include-env applies to collection, folder and request exports, not to --env.")
	case !curl && !e.check && *e.output == nil:
		return usage("Give --output, or use --check.")
	case e.replace && *e.output == nil:
		return usage("--replace needs --output.")
	}
	return nil
}

func (e *export) run(ctx context.Context, positional []string, std streams) error {
	if len(positional) > 0 {
		return usage("Unexpected argument “%s”.", positional[0])
	}
	if err := e.validate(); err != nil {
		return err
	}
	root := **e.collection
	snapshot, _, err := storage.ReadSnapshot(root)
	if err != nil {
		return fail(exitUnreadable, "%v", err)
	}
	scope, err := e.scope(snapshot)
	if err != nil {
		return err
	}
	inclusion, err := e.inclusion(snapshot)
	if err != nil {
		return err
	}
	journal := ""
	if support, err := storage.SupportDirectory(); err == nil {
		journal = storage.JournalDirectory(support)
	}
	source, err := interchange.Capture(root, scope, inclusion, journal)
	if err != nil {
		if x, ok := errors.AsType[*interchange.ExportError](err); ok && x.Kind == interchange.ExportNotFound {
			return usage("%v", err)
		}
		return fail(exitUnreadable, "%v", err)
	}

	options := interchange.ExportOptions{Redact: e.redact, Curl: interchange.CurlValues{Shared: e.resolveShared}}
	if e.resolveShared && len(source.Environments) > 0 {
		id := source.Environments[0].ID()
		options.Curl.Environment = &id
	}
	plan, err := interchange.PlanExport(source, interchange.ExportFormat(e.format), options)
	if err != nil {
		return fail(exitFailure, "%v", err)
	}
	blockers := plan.Blockers(e.allowLossy)

	published := ""
	finish := func(outcome error) error {
		e.emit(std, plan, published, blockers)
		return outcome
	}
	if len(blockers) > 0 {
		code := exitUsage
		var redactable, lossy bool
		for _, f := range blockers {
			switch f.Code {
			case "unsupported-content", "duplicate-id", "unreadable-file", "interrupted-operation":
				if f.Severity == interchange.Fatal {
					code = exitUnreadable
				}
			}
			redactable = redactable || f.Severity == interchange.Security
			lossy = lossy || f.Severity == interchange.Lossy
		}
		var hints []string
		if redactable {
			hints = append(hints, "--redact exports a redacted copy")
		}
		if lossy {
			hints = append(hints, "--allow-lossy accepts the differences")
		}
		message := "Export refused."
		if len(hints) > 0 {
			message += " " + strings.Join(hints, "; ") + "."
		}
		return finish(fail(code, "%s", message))
	}
	if ctx.Err() != nil {
		return fail(exitCanceled, "Interrupted. Nothing was written.")
	}
	if e.check {
		return finish(nil)
	}
	if text, ok := plan.Artifact.Text(); ok {
		if _, err := io.WriteString(std.out, text); err != nil {
			return fail(exitFailure, "Writing the command: %v", err)
		}
		return finish(nil)
	}

	destination, err := filepath.Abs(**e.output)
	if err != nil {
		return finish(fail(exitFailure, "%v", err))
	}
	publish := interchange.PublishOptions{AllowLossy: e.allowLossy}
	if e.replace {
		if found := interchange.Inspect(destination); found.Kind == interchange.DestinationFile {
			publish.Replacing = found.Fingerprint
		}
	}
	published, err = interchange.Publish(ctx, plan, destination, publish)
	if err != nil {
		published = ""
		x, _ := errors.AsType[*interchange.ExportError](err)
		switch {
		case x != nil && x.Kind == interchange.ExportCancelled:
			return fail(exitCanceled, "Interrupted. Nothing was written.")
		case x != nil && x.Kind == interchange.ExportChanged:
			return finish(fail(exitUnreadable, "%v", err))
		}
		return finish(fail(exitFailure, "%v", err))
	}
	if e.report == "text" {
		fmt.Fprintln(std.err, "Exported to "+published)
	}
	return finish(nil)
}

func (e *export) scope(snapshot storage.Snapshot) (interchange.Scope, error) {
	for _, selected := range []struct {
		value      *string
		kind, name string
	}{{*e.folder, interchange.ScopeFolder, "folder"}, {*e.request, interchange.ScopeRequest, "request"}} {
		if selected.value == nil {
			continue
		}
		id, err := model.ParseID(*selected.value)
		if err != nil {
			return interchange.Scope{}, usage("“%s” is not a %s id.", *selected.value, selected.name)
		}
		return interchange.Scope{Kind: selected.kind, ID: id}, nil
	}
	if len(*e.environments) > 0 && e.format != "curl" {
		ids, err := environmentIDs(*e.environments, snapshot.Environments)
		return interchange.Scope{Kind: interchange.ScopeEnvironments, Environments: ids}, err
	}
	return interchange.Scope{Kind: interchange.ScopeCollection}, nil
}

// inclusion says which environments go along; nil is the scope's default.
func (e *export) inclusion(snapshot storage.Snapshot) (*interchange.Inclusion, error) {
	selectors := *e.include
	if e.format == "curl" {
		// The environment whose shared values --resolve-shared substitutes, and nothing else.
		selectors = *e.environments
	} else if len(selectors) == 0 {
		return nil, nil
	} else if slices.Equal(selectors, []string{"all"}) {
		return &interchange.Inclusion{Mode: interchange.IncludeAll}, nil
	} else if slices.Equal(selectors, []string{"none"}) {
		return &interchange.Inclusion{Mode: interchange.IncludeNone}, nil
	} else if slices.Contains(selectors, "all") || slices.Contains(selectors, "none") {
		return nil, usage("--include-env all and none can't be combined with other values.")
	}
	ids, err := environmentIDs(selectors, snapshot.Environments)
	return &interchange.Inclusion{Mode: interchange.IncludeOnly, IDs: ids}, err
}

func (e *export) emit(std streams, plan *interchange.ExportPlan, published string, blockers []interchange.Finding) {
	if e.report == "text" {
		printFindings(std.err, plan.Findings, blockers, e.allowLossy, plan.Redacted)
		s := plan.Summary
		line := fmt.Sprintf("%s: %s, %s, %s", plan.Format.Title(), plural(s.Requests, "request"), plural(s.Folders, "folder"), plural(s.Environments, "environment"))
		if s.ContextFolders > 0 {
			line += fmt.Sprintf(" (+%s as context)", plural(s.ContextFolders, "ancestor folder"))
		}
		fmt.Fprintln(std.err, line+".")
		return
	}
	document := jsonfile.Object{
		"format": string(plan.Format), "redacted": plan.Redacted, "findings": jsonFindings(plan.Findings, blockers, true),
		"summary": jsonfile.Object{"folders": plan.Summary.Folders, "requests": plan.Summary.Requests,
			"environments": plan.Summary.Environments, "contextFolders": plan.Summary.ContextFolders, "files": plan.Summary.Files},
	}
	if published != "" {
		document["published"] = published
	}
	// Standard output carries the cURL command; the report then goes to standard error.
	to := std.out
	if plan.Artifact.Layout == interchange.LayoutText && !e.check {
		to = std.err
	}
	writeJSON(to, document)
}
