package interchange

import "testing"

func TestYamlScalarsNeverChangeTheDocumentStructure(t *testing.T) {
	value := obj{
		{"k", "line\nbreak \"quoted\" \\ tab\t # not a comment: - [x] {y} & *z"},
		{"weird key", []any{"\x07bell \u0085nel \u2028ls \ufeffbom é 🙂", 3, false, nil}},
		{"empty", []any{}},
		{"nested", []any{obj{{"a", obj{{"b", "c"}}}, {"d", []any{"e"}}}}},
	}
	want := `k: "line\nbreak \"quoted\" \\ tab\t # not a comment: - [x] {y} & *z"
"weird key":
  - "\x07bell \x85nel \u2028ls \uFEFFbom é 🙂"
  - 3
  - false
  - null
empty: []
nested:
  - a:
      b: "c"
    d:
      - "e"
`
	if got := string(yamlFile(value)); got != want {
		t.Errorf("got:\n%s", got)
	}
}
