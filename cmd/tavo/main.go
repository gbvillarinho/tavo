// Command tavo sends, imports and exports requests from Tavo collections.
//
// Exit codes: 0 success, 1 operation failure, 2 usage or configuration error, 3 collection or file could
// not be read, 130 canceled.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
)

const (
	exitFailure    = 1
	exitUsage      = 2
	exitUnreadable = 3
	exitCanceled   = 130
)

// command is one subcommand: its help text and its flags, registered by setup, which returns what to run.
type command struct {
	name, summary, discussion, arguments string
	setup                                func(*flag.FlagSet) func(context.Context, []string, streams) error
}

type streams struct {
	in       io.Reader
	out, err io.Writer
}

var commands = []command{sendCommand, exportCommand, importCommand}

// exitError ends the program with a message and a code.
type exitError struct {
	code    int
	message string
}

func (e *exitError) Error() string { return e.message }

func fail(code int, format string, args ...any) error {
	return &exitError{code, fmt.Sprintf(format, args...)}
}

func usage(format string, args ...any) error { return fail(exitUsage, format, args...) }

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	code := run(ctx, os.Args[1:], streams{os.Stdin, os.Stdout, os.Stderr})
	stop()
	os.Exit(code)
}

func run(ctx context.Context, args []string, std streams) int {
	stdout, stderr := std.out, std.err
	name := ""
	if len(args) > 0 {
		name, args = args[0], args[1:]
	}
	switch name {
	case "", "-h", "-help", "--help":
		printHelp(stdout)
		return 0
	case "--version", "-version":
		fmt.Fprintln(stdout, model.Version)
		return 0
	case "help":
		if len(args) > 0 {
			name, args = args[0], []string{"--help"}
			break
		}
		printHelp(stdout)
		return 0
	}
	for _, c := range commands {
		if c.name != name {
			continue
		}
		flags := flag.NewFlagSet(c.name, flag.ContinueOnError)
		flags.SetOutput(io.Discard)
		action := c.setup(flags)
		positional, err := parse(flags, args)
		if errors.Is(err, flag.ErrHelp) {
			printCommandHelp(stdout, c, flags)
			return 0
		}
		if err != nil {
			err = usage("%v\nSee “tavo help %s”.", err, c.name)
		} else {
			err = action(ctx, positional, std)
		}
		return report(err, stderr)
	}
	return report(usage("Unknown command “%s”. See “tavo --help”.", name), stderr)
}

// parse reads flags given before, between or after positional arguments.
func parse(flags *flag.FlagSet, args []string) ([]string, error) {
	var positional []string
	for {
		if err := flags.Parse(args); err != nil {
			return nil, err
		}
		if flags.NArg() == 0 {
			return positional, nil
		}
		positional = append(positional, flags.Arg(0))
		args = flags.Args()[1:]
	}
}

func report(err error, stderr io.Writer) int {
	if err == nil {
		return 0
	}
	code := exitFailure
	if e, ok := errors.AsType[*exitError](err); ok {
		code = e.code
	}
	if err.Error() != "" {
		fmt.Fprintln(stderr, "tavo: "+err.Error())
	}
	return code
}

func printHelp(w io.Writer) {
	fmt.Fprint(w, "Send, import and export requests from Tavo collections.\n\nUsage: tavo <command> [options]\n\nCommands:\n")
	for _, c := range commands {
		fmt.Fprintf(w, "  %-8s %s\n", c.name, c.summary)
	}
	fmt.Fprint(w, "\nRun “tavo help <command>” for each command's options and exit codes.\n")
}

func printCommandHelp(w io.Writer, c command, flags *flag.FlagSet) {
	fmt.Fprintf(w, "%s\n\n%s\n\nUsage: tavo %s %s\n\nOptions:\n", c.summary, c.discussion, c.name, c.arguments)
	flags.VisitAll(func(f *flag.Flag) {
		value, help := flag.UnquoteUsage(f)
		if value != "" {
			value = " <" + value + ">"
		}
		fmt.Fprintf(w, "  --%s%s\n        %s\n", f.Name, value, strings.ReplaceAll(help, "\n", "\n        "))
	})
}

// list is a repeatable string flag.
func list(flags *flag.FlagSet, name, help string) *[]string {
	values := &[]string{}
	flags.Func(name, help, func(v string) error {
		*values = append(*values, v)
		return nil
	})
	return values
}

// optional is a string flag that tells “not given” apart from an empty value.
func optional(flags *flag.FlagSet, name, help string) **string {
	var value *string
	flags.Func(name, help, func(v string) error {
		value = &v
		return nil
	})
	return &value
}
