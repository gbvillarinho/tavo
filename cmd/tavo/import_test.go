package main

import (
	"bytes"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

// importRun runs tavo import with stdin as its standard input.
func importRun(t *testing.T, support, stdin string, args ...string) result {
	t.Helper()
	command := exec.Command(binary, append([]string{"import"}, args...)...)
	command.Env = append(os.Environ(), "TAVO_SUPPORT_DIRECTORY="+support)
	var out, errOut bytes.Buffer
	command.Stdin, command.Stdout, command.Stderr = strings.NewReader(stdin), &out, &errOut
	err := command.Run()
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) {
		t.Fatal(err)
	}
	return result{command.ProcessState.ExitCode(), out.Bytes(), errOut.String()}
}

func importFile(name string) string { return filepath.Join("..", "..", "testdata", "import", name) }

func exists(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

func TestCreatesACollectionAndNeverOverwrites(t *testing.T) {
	directory := t.TempDir()
	output := filepath.Join(directory, "Shop")
	fixture := importFile("bruno-bru")
	// Lossy parts need --allow-lossy.
	importRun(t, directory, "", fixture, "--output", output).expect(t, 2)
	if exists(output) {
		t.Fatal("something was written")
	}

	result := importRun(t, directory, "", fixture, "--output", output, "--allow-lossy").
		expect(t, 0, "Imported to", "not saved: the command line can't write to the system keychain")
	if strings.Contains(result.stderr, "fixture-password-not-real") {
		t.Errorf("the password is in the report")
	}
	snapshot, _, err := storage.ReadSnapshot(output)
	if err != nil {
		t.Fatal(err)
	}
	if len(snapshot.Requests) != 6 || len(snapshot.Environments) != 2 {
		t.Errorf("%d requests, %d environments", len(snapshot.Requests), len(snapshot.Environments))
	}
	importRun(t, directory, "", fixture, "--output", output, "--allow-lossy").expect(t, 1)
}

func TestCheckReportsJSONAndWritesNothing(t *testing.T) {
	directory := t.TempDir()
	result := importRun(t, directory, "", importFile("petstore-openapi-3.0.yaml"), "--check", "--report", "json").expect(t, 0)
	report := decodeReport(t, result.stdout)
	if report.Format != "openAPI" || report.Summary["requests"] != 4 {
		t.Errorf("report: %s", result.stdout)
	}
	if got := testsupport.Entries(t, directory); !slices.Equal(got, []string{}) {
		t.Errorf("entries: %v", got)
	}
}

func TestReadsStandardInputAndAddsToAnExistingCollection(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	importRun(t, directory, "curl -X POST https://api.example.test/ping -d 'a=1'", "-", "--into", fixture.Root).expect(t, 0)
	snapshot, _, err := storage.ReadSnapshot(fixture.Root)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.ContainsFunc(snapshot.Requests, func(r storage.RequestEntry) bool { return r.Document.Name == "POST api.example.test/ping" }) {
		t.Errorf("the request was not added")
	}
}

func TestMalformedAndUnsupportedInputExitWithDistinctCodes(t *testing.T) {
	directory := t.TempDir()
	importRun(t, directory, `{"openapi": "3.0.0", "paths": {`, "-", "--check").expect(t, 3)
	importRun(t, directory, "curl https://a.test/$(id)", "-", "--check").expect(t, 2)
	importRun(t, directory, "", filepath.Join(directory, "missing.json"), "--check").expect(t, 3)
}
