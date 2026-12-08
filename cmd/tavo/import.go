package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"path/filepath"
	"unicode/utf8"

	"github.com/gbvillarinho/tavo/internal/interchange"
	"github.com/gbvillarinho/tavo/internal/jsonfile"
	"github.com/gbvillarinho/tavo/internal/storage"
)

// The most tavo import reads from standard input, as for a file.
const maxStandardInput = 64 << 20

// tavo import uses the same detection, mappings, credential handling and publication as the app (ADR 0009).
// Nothing in the input is run or sent. The CLI doesn't write to the credential store, so recognized
// credentials become secret variables without values (or stay as text with --credentials plain).
var importCommand = command{
	name:    "import",
	summary: "Import a Tavo, Bruno, Postman, Insomnia, OpenAPI, HAR, cURL or variables file as a collection.",
	discussion: "The format is detected from the content. Give a file, a collection folder, or - for standard input.\n" +
		"--output creates a new collection folder; --into adds the import to an existing collection as one new\n" +
		"folder (or request) with its environments, never replacing anything. Differences the import can't\n" +
		"represent are refused unless --allow-lossy accepts them. Exit codes: 0 imported (or --check passed),\n" +
		"1 destination or write failure, 2 usage error, unsupported input or an unaccepted finding,\n" +
		"3 unreadable or malformed input, 130 interrupted before anything was written.",
	arguments: "<path> (--output <path> | --into <path> | --check) [options]",
	setup: func(flags *flag.FlagSet) func(context.Context, []string, streams) error {
		var i importer
		i.output = optional(flags, "output", "Create the collection in this new folder (`path`).")
		i.into = optional(flags, "into", "Add the import to this existing collection folder (`path`).")
		i.name = optional(flags, "name", "`Name` for the new collection (default: the imported name).")
		flags.StringVar(&i.variables, "variables", "keep", "With --into: on a collection variable with the same name, `keep|replace` the existing value.")
		flags.StringVar(&i.credentials, "credentials", "secrets", "Recognized credentials, `secrets|plain`: secret variables (no value saved from the CLI) or kept as\ntext in the files.")
		flags.BoolVar(&i.check, "check", false, "Review the import and report findings without writing anything.")
		flags.BoolVar(&i.allowLossy, "allow-lossy", false, "Accept parts the import can't represent exactly; they are reported.")
		flags.StringVar(&i.report, "report", "text", "How to report findings, `text|json`: text on standard error, or json on standard output.")
		return i.run
	},
}

type importer struct {
	output, into, name             **string
	variables, credentials, report string
	check, allowLossy              bool
}

func (i *importer) validate(positional []string) error {
	switch {
	case len(positional) != 1:
		return usage("Give one file or folder to import, or - for standard input.")
	case i.variables != "keep" && i.variables != "replace":
		return usage("--variables is keep or replace, not “%s”.", i.variables)
	case i.credentials != "secrets" && i.credentials != "plain":
		return usage("--credentials is secrets or plain, not “%s”.", i.credentials)
	case i.report != "text" && i.report != "json":
		return usage("--report is text or json, not “%s”.", i.report)
	case *i.output != nil && *i.into != nil:
		return usage("--output and --into are different destinations; use one.")
	case !i.check && *i.output == nil && *i.into == nil:
		return usage("Give --output or --into, or use --check.")
	case *i.name != nil && *i.output == nil:
		return usage("--name applies to --output.")
	}
	return nil
}

func (i *importer) run(ctx context.Context, positional []string, std streams) error {
	if err := i.validate(positional); err != nil {
		return err
	}
	source, err := importSource(ctx, positional[0], std.in)
	var plan *interchange.ImportPlan
	if err == nil {
		options := interchange.ImportOptions{}
		if i.credentials == "plain" {
			options.Credentials = interchange.CredentialsPlainText
		}
		plan, err = interchange.PlanImport(ctx, source, options)
	}
	if err != nil {
		if x, ok := errors.AsType[*interchange.ImportError](err); ok {
			switch x.Kind {
			case interchange.ImportCancelled:
				return interrupted()
			case interchange.ImportUnsupported, interchange.ImportTooLarge:
				return usage("%v", err)
			}
		}
		return fail(exitUnreadable, "%v", err)
	}

	var blockers []interchange.Finding
	fatal := false
	for _, f := range plan.Findings {
		fatal = fatal || f.Severity == interchange.Fatal
		if f.Severity == interchange.Fatal || f.Severity == interchange.Lossy && !i.allowLossy {
			blockers = append(blockers, f)
		}
	}
	if len(blockers) > 0 {
		i.emit(std, plan, "", nil, blockers)
		if fatal {
			return usage("Import refused.")
		}
		return usage("Import refused. --allow-lossy accepts the differences.")
	}
	if i.check {
		i.emit(std, plan, "", nil, nil)
		return nil
	}

	written, conflicts, err := i.write(ctx, plan)
	if err != nil {
		if x, ok := errors.AsType[*interchange.ImportError](err); ok && x.Kind == interchange.ImportCancelled {
			return interrupted()
		}
		i.emit(std, plan, "", nil, nil)
		return fail(exitFailure, "%v", err)
	}
	i.emit(std, plan, written, conflicts, nil)
	if i.report == "text" {
		fmt.Fprintln(std.err, "Imported to "+written)
	}
	return nil
}

func interrupted() error { return fail(exitCanceled, "Interrupted. Nothing was written.") }

// write creates the new collection or adds to the existing one, and returns where it wrote.
func (i *importer) write(ctx context.Context, plan *interchange.ImportPlan) (string, []interchange.Conflict, error) {
	if into := *i.into; into != nil {
		support, err := storage.SupportDirectory()
		if err != nil {
			return "", nil, err
		}
		store, err := storage.Open(*into, storage.Options{JournalDirectory: storage.JournalDirectory(support)})
		if err != nil {
			return "", nil, err
		}
		policy := interchange.KeepExisting
		if i.variables == "replace" {
			policy = interchange.UseImported
		}
		prepared := plan.Prepare(store.Snapshot(), nil, policy)
		if _, err := interchange.CommitImport(ctx, store, prepared); err != nil {
			return "", nil, err
		}
		return store.Snapshot().Root, prepared.Conflicts, nil
	}
	name := plan.Content.Manifest.Name
	if *i.name != nil {
		name = **i.name
	}
	path, err := filepath.Abs(**i.output)
	if err != nil {
		return "", nil, err
	}
	return path, nil, interchange.CreateImported(ctx, plan.PrepareNewCollection(name), path)
}

// importSource is a path, or the text read from standard input for -. Interrupting a read that is waiting
// for input is reported at once.
func importSource(ctx context.Context, input string, stdin io.Reader) (interchange.ImportSource, error) {
	if input != "-" {
		return interchange.ImportSource{Path: input}, nil
	}
	type read struct {
		data []byte
		err  error
	}
	done := make(chan read, 1)
	go func() {
		data, err := io.ReadAll(io.LimitReader(stdin, maxStandardInput+1))
		done <- read{data, err}
	}()
	select {
	case <-ctx.Done():
		return interchange.ImportSource{}, &interchange.ImportError{Kind: interchange.ImportCancelled}
	case r := <-done:
		switch {
		case r.err != nil:
			return interchange.ImportSource{}, &interchange.ImportError{Kind: interchange.ImportUnreadable, Reason: "Standard input could not be read."}
		case len(r.data) > maxStandardInput:
			return interchange.ImportSource{}, &interchange.ImportError{Kind: interchange.ImportTooLarge, Reason: "Standard input is larger than 64 MB, the most Tavo imports."}
		case !utf8.Valid(r.data):
			return interchange.ImportSource{}, &interchange.ImportError{Kind: interchange.ImportMalformed, Reason: "Standard input is not UTF-8 text."}
		}
		return interchange.ImportSource{Text: string(r.data), Name: "Imported"}, nil
	}
}

func (i *importer) emit(std streams, plan *interchange.ImportPlan, written string, conflicts []interchange.Conflict, blockers []interchange.Finding) {
	// The CLI doesn't write to the credential store: say which secrets need a value.
	unsaved := len(plan.SecretValues)
	s := plan.Summary()
	if i.report == "text" {
		printFindings(std.err, plan.Findings, blockers, i.allowLossy, false)
		for _, c := range conflicts {
			fmt.Fprintln(std.err, "conflict: "+c.Message)
		}
		if unsaved > 0 {
			were, them := "s were", "them"
			if unsaved == 1 {
				were, them = " was", "it"
			}
			fmt.Fprintf(std.err, "note: %d secret value%s not saved: the command line can't write to the system keychain. Set %s in Tavo.\n", unsaved, were, them)
		}
		fmt.Fprintf(std.err, "%s: %s, %s, %s, %s (%d secret).\n", plan.FormatTitle, plural(s.Requests, "request"), plural(s.Folders, "folder"),
			plural(s.Environments, "environment"), plural(s.Variables, "variable"), s.Secrets)
		return
	}
	list := []any{}
	for _, c := range conflicts {
		list = append(list, jsonfile.Object{"kind": c.Kind, "name": c.Name, "message": c.Message})
	}
	document := jsonfile.Object{
		"format": string(plan.Format), "formatTitle": plan.FormatTitle, "conflicts": list,
		"findings": jsonFindings(plan.Findings, blockers, false),
		"summary": jsonfile.Object{"folders": s.Folders, "requests": s.Requests, "environments": s.Environments,
			"variables": s.Variables, "secrets": s.Secrets, "unsavedSecretValues": unsaved},
	}
	if written != "" {
		document["written"] = written
	}
	writeJSON(std.out, document)
}
