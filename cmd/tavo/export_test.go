package main

import (
	"encoding/json"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

func exportRun(t *testing.T, args ...string) result {
	t.Helper()
	return tavo(t, "", nil, append([]string{"export"}, args...)...)
}

type jsonReport struct {
	Format    string `json:"format"`
	Published string `json:"published"`
	Written   string `json:"written"`
	Summary   map[string]int
	Findings  []struct {
		Code     string `json:"code"`
		Severity string `json:"severity"`
		Blocking bool   `json:"blocking"`
	}
}

func decodeReport(t *testing.T, text []byte) jsonReport {
	t.Helper()
	var report jsonReport
	// The report may be followed by the "tavo: …" message on the same stream.
	if err := json.NewDecoder(strings.NewReader(string(text))).Decode(&report); err != nil {
		t.Fatalf("%v: %s", err, text)
	}
	return report
}

func requestCount(t *testing.T, root string) int {
	t.Helper()
	snapshot, _, err := storage.ReadSnapshot(root)
	if err != nil {
		t.Fatal(err)
	}
	return len(snapshot.Requests)
}

func TestExportsTheCollectionAndReportsWhatItWrote(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	output := filepath.Join(directory, "copy")
	result := exportRun(t, "--collection", fixture.Root, "--output", output).expect(t, 0, "Exported to")
	if len(result.stdout) != 0 {
		t.Errorf("stdout: %s", result.stdout)
	}
	if got := requestCount(t, output); got != 5 {
		t.Errorf("%d requests", got)
	}
	// A second run never overwrites the folder, and --replace never replaces one.
	exportRun(t, "--collection", fixture.Root, "--output", output).expect(t, 1)
	exportRun(t, "--collection", fixture.Root, "--output", output, "--replace").expect(t, 1)
}

func TestLossyAndCredentialFindingsAreRefusedUntilAccepted(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	canary := "canary-cli-9XY"
	health := model.RequestDocument{ID: fixture.Health, Name: "Health", Order: 1024, Auth: model.Auth{Type: model.AuthInherit}, HTTP: model.NewHTTPRequest()}
	health.HTTP.URL = "https://api.example.test/health"
	health.HTTP.Headers = []model.KeyValue{testsupport.Disabled("X-Api-Key", canary)}
	fixture.PutRequest(health, "health.request.json")
	output := filepath.Join(directory, "shop.json")
	base := []string{"--collection", fixture.Root, "--format", "postman", "--include-env", "none", "--output", output}
	with := func(extra ...string) []string { return append(slices.Clone(base), extra...) }

	refused := exportRun(t, with("--report", "json")...).expect(t, 2, "--redact", "--allow-lossy")
	var credential, lossy bool
	for _, f := range decodeReport(t, refused.stdout).Findings {
		credential = credential || f.Code == "credential-detected" || f.Code == "credential-suspected"
		lossy = lossy || f.Severity == "lossy" && f.Blocking
	}
	if !credential || !lossy {
		t.Errorf("report: %s", refused.stdout)
	}
	if exists(output) {
		t.Fatal("something was written")
	}
	// Accepting differences does not accept credentials.
	exportRun(t, with("--allow-lossy")...).expect(t, 2)

	accepted := exportRun(t, with("--allow-lossy", "--redact", "--report", "json")...).expect(t, 0)
	if published := decodeReport(t, accepted.stdout).Published; filepath.Base(published) != "shop.json" {
		t.Errorf("published: %q", published)
	}
	for _, text := range []string{string(refused.stdout), refused.stderr, string(accepted.stdout), accepted.stderr, testsupport.ReadFile(t, output)} {
		if strings.Contains(text, canary) {
			t.Errorf("the credential appears in %s", text)
		}
	}
}

func TestCheckWritesNothing(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	exportRun(t, "--collection", fixture.Root, "--folder", fixture.Admin.String(), "--check").
		expect(t, 0, "1 request, 1 folder, 0 environments")
	if got := testsupport.Entries(t, directory); !slices.Equal(got, []string{"Shop"}) {
		t.Errorf("entries: %v", got)
	}
}

func TestCurlGoesToStandardOutputAndTheReportElsewhere(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	result := exportRun(t, "--collection", fixture.Root, "--request", fixture.GetUser.String(), "--format", "curl", "--report", "json").expect(t, 0)
	command := string(result.stdout)
	if !strings.HasPrefix(command, "curl -q ") || !strings.Contains(command, "--url '{{base}}/users/{{user-id}}?fields=id,name&tag=a&tag='") {
		t.Errorf("command: %s", command)
	}
	if got := decodeReport(t, []byte(result.stderr)).Format; got != "curl" {
		t.Errorf("format: %q", got)
	}

	shared := exportRun(t, "--collection", fixture.Root, "--request", fixture.GetUser.String(), "--format", "curl", "--resolve-shared", "--env", "Dev").expect(t, 0)
	for _, want := range []string{"http://localhost:8080/users/42", "Bearer {{token}}"} {
		if !strings.Contains(string(shared.stdout), want) {
			t.Errorf("no %s in %s", want, shared.stdout)
		}
	}
}

func TestUsageErrorsExitWithTwo(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	for _, args := range [][]string{
		{"--format", "curl", "--output", "x"},
		{"--format", "curl"},
		{"--folder", "not-a-uuid", "--check"},
		{"--check", "--env", "Nope"},
		{"--check", "--resolve-shared"},
		{"--output"},
		{"--folder", "", "--check"},
	} {
		exportRun(t, append([]string{"--collection", fixture.Root}, args...)...).expect(t, 2)
	}
	if got := testsupport.Entries(t, directory); !slices.Equal(got, []string{"Shop"}) {
		t.Errorf("entries: %v", got)
	}
}

func TestUnreadableOrInconsistentCollectionsExitWithThree(t *testing.T) {
	directory := t.TempDir()
	exportRun(t, "--collection", filepath.Join(directory, "nothing"), "--check").expect(t, 3)
	fixture := testsupport.NewExportFixture(t, directory)
	fixture.Write("users/broken.request.json", "{ broken")
	exportRun(t, "--collection", fixture.Root, "--check").expect(t, 3, "users/broken.request.json")
}
