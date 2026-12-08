package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/template"
	"github.com/gbvillarinho/tavo/internal/transport"
	"github.com/gbvillarinho/tavo/internal/variables"
)

var sendCommand = command{
	name:       "send",
	summary:    "Send one saved request and write the response body to standard output.",
	discussion: "Exit codes: 0 response received (any HTTP status), 1 transport failure or truncated body, 2 usage or\nconfiguration error, 3 collection could not be read.",
	arguments:  "--collection <path> --request <id> [--env <name>] [--var <name=value>] [--secret-from-env <name=env_var>]",
	setup: func(flags *flag.FlagSet) func(context.Context, []string, streams) error {
		var s send
		flags.StringVar(&s.collection, "collection", "", "Path to the collection directory (`path`).")
		flags.StringVar(&s.request, "request", "", "The request `id` (the \"id\" in its .request.json file).")
		flags.StringVar(&s.environment, "env", "", "The environment to use, by `name` or id. Without it, no environment is used.")
		s.variables = list(flags, "var", "A temporary variable, `name=value`; overrides every other scope. Repeatable.")
		s.secrets = list(flags, "secret-from-env", "A temporary secret variable whose value is read from an environment variable of this\nprocess: `name=env_var`. It is never printed. Repeatable.")
		return s.run
	},
}

type send struct {
	collection, request, environment string
	variables, secrets               *[]string
}

func (s *send) run(ctx context.Context, positional []string, std streams) error {
	if len(positional) > 0 {
		return usage("Unexpected argument “%s”.", positional[0])
	}
	if s.collection == "" || s.request == "" {
		return usage("--collection and --request are required.")
	}
	requestID, err := model.ParseID(s.request)
	if err != nil {
		return usage("“%s” is not a request id.", s.request)
	}
	snapshot, _, err := storage.ReadSnapshot(s.collection)
	if err != nil {
		return fail(exitUnreadable, "%v", err)
	}
	entry, ok := snapshot.Request(requestID)
	if !ok {
		var skipped strings.Builder
		for _, issue := range snapshot.Issues {
			fmt.Fprintf(&skipped, "\n  %s: %s", issue.Path, issue.Message)
		}
		return usage("No request with id %s in %s.%s", requestID, snapshot.Root, skipped.String())
	}
	if !entry.CanSend() {
		return fail(exitUnreadable, "%s can't be sent: %s", entry.RelativePath, entry.Restriction)
	}

	// Same resolver and secret lookup as the app. Credential store values exist only for collections the
	// app has opened on this computer (they are keyed by its local identity). An unreadable local.json
	// is ignored: the CLI never writes it.
	var local storage.LocalState
	if support, err := storage.SupportDirectory(); err == nil {
		if _, err := storage.ReadLocalFile(support, storage.StateFileName, &local); err != nil {
			local = storage.LocalState{}
		}
	}
	var localID *model.ID
	overrides := map[model.ID]string{}
	if c, ok := local.CollectionAt(snapshot.Root); ok {
		localID, overrides = &c.ID, c.OverrideValues()
	}
	resolutionContext, err := s.context(snapshot, overrides, local.Globals)
	if err != nil {
		return err
	}
	resolution := resolutionContext.ResolveRequest(entry.Document.HTTP, variables.StoreLookup(secrets.NewKeychain(secrets.Service), localID))
	if !resolution.CanSend() {
		var problems strings.Builder
		for _, p := range resolution.Problems {
			problems.WriteString("\n  " + p.Error())
		}
		if slices.ContainsFunc(resolution.Problems, func(p variables.Problem) bool { return p.Kind == variables.SecretMissing }) {
			problems.WriteString("\nPass secrets with --secret-from-env NAME=ENV_VAR.")
		}
		return usage("The request can't be sent:%s", problems.String())
	}

	execution := transport.NewExecutor().Execute(ctx, resolution.Request)
	for _, warning := range append(resolution.Warnings, execution.Warnings...) {
		fmt.Fprintln(std.err, "warning: "+resolution.Redact(warning))
	}
	if f := execution.Failure; f != nil {
		code := exitFailure
		if f.Category == transport.Canceled {
			code = exitCanceled
		}
		return fail(code, "%s", resolution.Redact(f.Title+": "+f.Message))
	}
	response := execution.Response
	protocol := ""
	if execution.Metrics != nil && execution.Metrics.Protocol != "" {
		protocol = " · " + execution.Metrics.Protocol
	}
	fmt.Fprintf(std.err, "%s · %s · %s%s\n", strings.TrimSpace(fmt.Sprintf("%d %s", response.StatusCode, response.Reason)),
		transport.FormatDuration(execution.Duration), transport.FormatByteCount(int64(len(response.Body))), protocol)
	if _, err := std.out.Write(response.Body); err != nil {
		return fail(exitFailure, "Writing the response: %v", err)
	}
	if t := response.Truncation; t != nil {
		return fail(exitFailure, "The body exceeded %d bytes; only the beginning was written.", t.Limit)
	}
	return nil
}

// context assembles the variables: --var and --secret-from-env, then the selected environment, the
// collection and this computer's global variables and overrides, in that order of precedence.
func (s *send) context(snapshot storage.Snapshot, overrides map[model.ID]string, globals []model.VariableBinding) (variables.Context, error) {
	var temporary []variables.Definition
	source := variables.Source{Kind: variables.SourceTemporary}
	for _, argument := range *s.variables {
		name, value, err := pair(argument, "--var")
		if err != nil {
			return variables.Context{}, err
		}
		temporary = append(temporary, variables.Definition{Name: name, Value: value, Enabled: true, Source: source})
	}
	for _, argument := range *s.secrets {
		name, variable, err := pair(argument, "--secret-from-env")
		if err != nil {
			return variables.Context{}, err
		}
		value, ok := os.LookupEnv(variable)
		if !ok {
			return variables.Context{}, usage("--secret-from-env: the environment variable %s is not set.", variable)
		}
		temporary = append(temporary, variables.Definition{Name: name, Value: value, ValueKind: variables.SecretTextValue, Enabled: true, Source: source})
	}

	var environmentID *model.ID
	if s.environment != "" {
		var matches []storage.EnvironmentEntry
		var names []string
		for _, e := range snapshot.Environments {
			if strings.EqualFold(e.ID().String(), s.environment) {
				matches = append(matches, e)
			}
			names = append(names, "“"+e.Document.Name+"”")
		}
		for _, e := range snapshot.Environments {
			if e.Document.Name == s.environment {
				matches = append(matches, e)
			}
		}
		switch {
		case len(matches) == 0:
			available := strings.Join(names, ", ")
			if available == "" {
				available = "none"
			}
			return variables.Context{}, usage("No environment named or with id “%s”. Available: %s.", s.environment, available)
		case len(matches) > 1:
			return variables.Context{}, usage("More than one environment is named “%s”. Use its id instead.", s.environment)
		}
		id := matches[0].ID()
		environmentID = &id
	}
	dynamic := variables.NewDynamicValues(time.Now(), model.NewID())
	return variables.Assemble(&snapshot, environmentID, overrides, globals, temporary, &dynamic), nil
}

func pair(argument, option string) (string, string, error) {
	name, value, ok := strings.Cut(argument, "=")
	if !ok || !template.IsValidName(name) {
		return "", "", usage("%s expects NAME=VALUE with a valid variable name, got “%s”.", option, argument)
	}
	return name, value, nil
}
