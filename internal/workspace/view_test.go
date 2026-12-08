package workspace

import (
	"context"
	"encoding/json"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/interchange"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

func window(w *Workspace) model.ID {
	id := model.NewID()
	w.OpenWindow(id)
	return id
}

func viewJSON(t *testing.T, v View) string {
	t.Helper()
	data, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func TestWhatAWindowDrawsNeverContainsSecretValues(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply { return testsupport.Text("ok", 200) })
	binding := secret("token")
	if !w.SaveBindings(Scope{Kind: ScopeCollection}, c.ID, []model.VariableBinding{binding}, AskCredentials) {
		t.Fatal("not saved")
	}
	s.secrets.Write(secrets.Account(c.ID, binding.ID), "s3cret-value")
	w.secretsChanged()
	item := addRequest(t, w, c, "Get", server.URL+"/p?key={{token}}", row("Authorization", "Bearer {{token}}"))
	id := window(w)
	w.Open(id, item, false)
	send(t, w, item)

	view := w.View(id)
	if got := viewJSON(t, view); strings.Contains(got, "s3cret-value") {
		t.Fatalf("the secret reached the view: %s", got)
	}
	if server.Requests()[0].Header.Get("Authorization") != "Bearer s3cret-value" {
		t.Fatal("the secret was not sent")
	}
	result := view.Editor.Result
	if result.Status != 200 || len(result.SentHeaders) == 0 || len(result.Timeline) == 0 {
		t.Fatalf("incomplete result: %+v", result)
	}
	if info := view.Editor.Tokens["token"]; info.Status != TokenSecret {
		t.Fatalf("token: %+v", info)
	}
	if view.Collections[0].Variables[0].SecretState != SecretStored || view.Collections[0].Variables[0].Marker == nil {
		t.Fatalf("variable row: %+v", view.Collections[0].Variables[0])
	}
}

func TestTheURLFieldKeepsWhatWasTypedUntilTheRowsChange(t *testing.T) {
	w := newSandbox(t).model()
	id := window(w)
	item := *w.View(id).Window.Selection
	w.SetDisplayURL(item, "https://example.test/a?flag")
	view := w.View(id)
	if view.Editor.URL != "https://example.test/a?flag" {
		t.Fatal("rewritten while typing: " + view.Editor.URL)
	}
	request := view.Editor.Document.HTTP
	request.Query[0].Value = "1"
	w.EditRequest(item, request)
	if got := w.View(id).Editor.URL; got != "https://example.test/a?flag=1" {
		t.Fatal("not following the rows: " + got)
	}
}

func TestImportSheetEnforcesBlockersAndWritesWhatWasReviewed(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	// A form body can't be represented, so the import is lossy.
	request := ImportRequest{Source: interchange.ImportSource{Text: "curl https://example.test -F a=b -H 'X-Name: v'", Name: "Pasted"}}
	preview, err := w.PreviewImport(context.Background(), "sheet", request)
	if err != nil {
		t.Fatal(err)
	}
	if !preview.HasLossy || !preview.Blocked {
		t.Fatalf("expected a lossy preview: %+v", preview)
	}
	if _, err := w.CommitImport(context.Background(), "sheet", "Imported", s.directory, false); err == nil {
		t.Fatal("imported without accepting the differences")
	}
	request.AcceptDifferences = true
	if _, err := w.PreviewImport(context.Background(), "sheet", request); err != nil {
		t.Fatal(err)
	}
	result, err := w.CommitImport(context.Background(), "sheet", "Imported", s.directory, false)
	if err != nil || result.Warning != "" || !strings.HasPrefix(result.Message, "Imported “Imported”: 1 request") {
		t.Fatalf("%+v %v", result, err)
	}
}

func TestExportSheetCopiesOnlyAReviewedUnblockedCommand(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	item := addRequest(t, w, c, "Get", "https://example.test", row("Authorization", "Bearer abcdef123456"))
	request := ExportRequest{Collection: c.ID, Scope: interchange.Scope{Kind: interchange.ScopeRequest, ID: item.Request}, Format: interchange.ExportCurl}
	preview := w.PreviewExport("sheet", request)
	if !preview.HasSecurity || !preview.Blocked || preview.Problem != "" {
		t.Fatalf("expected a blocked preview: %+v", preview)
	}
	if text, err := w.ExportText("sheet"); err == nil {
		t.Fatal("copied a credential: " + text)
	}
	request.Redact = true
	if preview = w.PreviewExport("sheet", request); preview.Blocked {
		t.Fatalf("still blocked: %+v", preview)
	}
	text, err := w.ExportText("sheet")
	if err != nil || strings.Contains(text, "abcdef123456") || !strings.HasPrefix(text, "curl") {
		t.Fatalf("%q %v", text, err)
	}
}
