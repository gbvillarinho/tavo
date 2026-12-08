package variables

import (
	"slices"
	"testing"
)

func TestDotEnvFilesAreParsedLikeShellsDo(t *testing.T) {
	text := "# comment\n" +
		"export BASE_URL=https://api.example.test\n" +
		"EMPTY=\n" +
		"QUOTED=\"two words # not a comment\"\n" +
		"SINGLE='raw \\n stays'\n" +
		"ESCAPED=\"line\\nbreak\"\n" +
		"INLINE=value # trailing comment\n" +
		"BASE_URL=http://override.test"
	got, err := ParseImport(text)
	if err != nil {
		t.Fatal(err)
	}
	want := []Imported{
		{"BASE_URL", "http://override.test"},
		{"EMPTY", ""},
		{"QUOTED", "two words # not a comment"},
		{"SINGLE", `raw \n stays`},
		{"ESCAPED", "line\nbreak"},
		{"INLINE", "value"},
	}
	if !slices.Equal(got, want) {
		t.Fatalf("got %q", got)
	}
}

func TestFlatJSONObjectsImportAndNestedOnesAreRefused(t *testing.T) {
	got, err := ParseImport(`{"port": 8080, "debug": true, "api_key": "k", "none": null}`)
	if err != nil {
		t.Fatal(err)
	}
	want := []Imported{{"api_key", "k"}, {"debug", "true"}, {"none", ""}, {"port", "8080"}}
	if !slices.Equal(got, want) {
		t.Fatalf("got %q", got)
	}
	var secret []string
	for _, v := range got {
		if v.LooksSecret() {
			secret = append(secret, v.Name)
		}
	}
	if !slices.Equal(secret, []string{"api_key"}) {
		t.Fatalf("looks secret: %q", secret)
	}
	for _, bad := range []string{`{"nested": {"a": 1}}`, "NO_EQUALS_SIGN", `A="unclosed`} {
		if _, err := ParseImport(bad); err == nil {
			t.Errorf("%q was accepted", bad)
		}
	}
}
