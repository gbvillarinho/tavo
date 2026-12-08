package variables

import (
	"errors"
	"fmt"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"slices"
	"strings"
	"testing"
	"time"
)

func literal(name, value string) model.VariableBinding {
	return model.VariableBinding{Name: name, Value: value, Enabled: true}
}

func parityContext(env, collection, globals []model.VariableBinding, temporary []Definition, overrides map[model.ID]string, dynamic *DynamicValues) Context {
	id := model.NewID()
	s := storage.Snapshot{Manifest: model.CollectionManifest{Variables: collection}, Environments: []storage.EnvironmentEntry{{Document: model.EnvironmentDocument{ID: id, Name: "Staging", Variables: env}}}}
	return Assemble(&s, &id, overrides, globals, temporary, dynamic)
}
func expectText(t *testing.T, c Context, input, want string) {
	t.Helper()
	if got := c.Resolve(input, nil).Text; got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}
func TestHigherScopesWinInOrder(t *testing.T) {
	e, c, g := []model.VariableBinding{literal("v", "environment")}, []model.VariableBinding{literal("v", "collection")}, []model.VariableBinding{literal("v", "global")}
	expectText(t, parityContext(e, c, g, []Definition{{Name: "v", Value: "temporary", Enabled: true}}, nil, nil), "{{v}}", "temporary")
	expectText(t, parityContext(e, c, g, nil, nil, nil), "{{v}}", "environment")
	expectText(t, parityContext(nil, c, g, nil, nil, nil), "{{v}}", "collection")
	expectText(t, parityContext(nil, nil, g, nil, nil, nil), "{{v}}", "global")
}
func TestALocalOverrideReplacesItsBindingWhereItSits(t *testing.T) {
	shared := literal("host", "shared.example")
	shared.ID = model.NewID()
	expectText(t, parityContext([]model.VariableBinding{shared}, nil, []model.VariableBinding{literal("host", "global")}, nil, map[model.ID]string{shared.ID: "localhost"}, nil), "{{host}}", "localhost")
	lower := literal("host", "collection")
	lower.ID = model.NewID()
	expectText(t, parityContext([]model.VariableBinding{literal("host", "environment")}, []model.VariableBinding{lower}, nil, nil, map[model.ID]string{lower.ID: "local"}, nil), "{{host}}", "environment")
}
func TestDisabledBindingsAreIgnoredAndEmptyIsAValue(t *testing.T) {
	off := literal("a", "off")
	off.Enabled = false
	c := parityContext([]model.VariableBinding{off, literal("b", "")}, []model.VariableBinding{literal("a", "on")}, nil, nil, nil, nil)
	expectText(t, c, "[{{a}}][{{b}}]", "[on][]")
	if len(c.Resolve("{{b}}", nil).Problems) != 0 {
		t.Fatal("empty value has problems")
	}
}
func TestTheFirstEnabledDuplicateInAScopeWins(t *testing.T) {
	expectText(t, parityContext([]model.VariableBinding{literal("a", "first"), literal("a", "second")}, nil, nil, nil, nil, nil), "{{a}}", "first")
}
func TestMissingDisabledAndSecretProblemsAreDistinct(t *testing.T) {
	off := literal("off", "x")
	off.Enabled = false
	secret := literal("token", "")
	secret.Secret = true
	c := parityContext([]model.VariableBinding{off, secret}, nil, []model.VariableBinding{literal("token", "fallback")}, nil, nil, nil)
	for _, tc := range []struct {
		input string
		kind  ProblemKind
	}{{"{{nope}}", Undefined}, {"{{off}}", Disabled}, {"{{token}}", SecretMissing}} {
		r := c.Resolve(tc.input, nil)
		if len(r.Problems) != 1 || r.Problems[0].Kind != tc.kind || r.Text != tc.input {
			t.Fatal(r)
		}
	}
	r := c.Resolve("{{token}}", func(SecretRef) SecretLookup { return SecretLookup{Err: errors.New("locked")} })
	if len(r.Problems) != 1 || r.Problems[0].Kind != SecretUnavailable || r.Problems[0].Detail != "locked" {
		t.Fatal(r)
	}
}
func TestASelectedEnvironmentThatNoLongerExistsIsAProblem(t *testing.T) {
	id := model.NewID()
	r := Assemble(&storage.Snapshot{}, &id, nil, nil, nil, nil).Resolve("plain", nil)
	if len(r.Problems) != 1 || r.Problems[0].Kind != EnvironmentMissing {
		t.Fatal(r)
	}
}
func TestNestedValuesResolveAgainstTheWholeContext(t *testing.T) {
	c := parityContext([]model.VariableBinding{literal("url", "{{scheme}}://{{host}}")}, []model.VariableBinding{literal("scheme", "https")}, []model.VariableBinding{literal("host", "api.test")}, nil, nil, nil)
	r := c.Resolve("{{url}}/v1", nil)
	if r.Text != "https://api.test/v1" || !slices.Equal(r.References, []string{"url"}) {
		t.Fatal(r)
	}
}
func TestCyclesAreReportedNotLooped(t *testing.T) {
	c := parityContext([]model.VariableBinding{literal("a", "{{b}}"), literal("b", "x{{a}}"), literal("self", "{{self}}")}, nil, nil, nil, nil, nil)
	for _, tc := range []struct {
		input string
		cycle []string
	}{{"{{a}}", []string{"a", "b", "a"}}, {"{{self}}", []string{"self", "self"}}} {
		r := c.Resolve(tc.input, nil)
		if len(r.Problems) != 1 || r.Problems[0].Kind != Cycle || !slices.Equal(r.Problems[0].Cycle, tc.cycle) {
			t.Fatal(r)
		}
	}
}
func TestDepthAndSizeAreBounded(t *testing.T) {
	var chain, doubling []model.VariableBinding
	for i := 0; i <= 40; i++ {
		v := "end"
		if i < 40 {
			v = fmt.Sprintf("{{v%d}}", i+1)
		}
		chain = append(chain, literal(fmt.Sprintf("v%d", i), v))
	}
	r := parityContext(chain, nil, nil, nil, nil, nil).Resolve("{{v0}}", nil)
	if len(r.Problems) != 1 || r.Problems[0].Kind != TooDeep || r.Problems[0].Name != "v32" {
		t.Fatal(r)
	}
	for i := 0; i <= 30; i++ {
		v := "xx"
		if i < 30 {
			v = fmt.Sprintf("{{d%d}}{{d%d}}", i+1, i+1)
		}
		doubling = append(doubling, literal(fmt.Sprintf("d%d", i), v))
	}
	r = parityContext(doubling, nil, nil, nil, nil, nil).Resolve("{{d0}}", nil)
	if !slices.ContainsFunc(r.Problems, func(p Problem) bool { return p.Kind == TooLarge }) || len(r.Text) > 2*MaxExpandedBytes {
		t.Fatal(r.Problems)
	}
}
func TestSyntax(t *testing.T) {
	c := parityContext([]model.VariableBinding{literal("name", "value")}, nil, nil, nil, nil, nil)
	for _, tc := range []struct{ in, want string }{{`\{{name}}`, `{{name}}`}, {`{{ name }}`, `{{ name }}`}, {`{{}}`, `{{}}`}, {`{{9lives}}`, `{{9lives}}`}, {`{{{name}}}`, `{value}`}, {`{"a":{{name}}}`, `{"a":value}`}, {`{{nämé}}`, `{{nämé}}`}, {`¿{{name}}✓`, `¿value✓`}} {
		t.Run(tc.in, func(t *testing.T) { expectText(t, c, tc.in, tc.want) })
	}
}
func TestNamesMayContainDotsAndHyphens(t *testing.T) {
	expectText(t, parityContext([]model.VariableBinding{literal("api.v1-url", "ok")}, nil, nil, nil, nil, nil), "{{api.v1-url}}", "ok")
}
func TestDynamicValuesAreOnePerSnapshotAndShownAsWrittenInPreviews(t *testing.T) {
	d := NewDynamicValues(time.Unix(1765000000, 0), model.MustParseID("0B6F2C1E-3D8A-4E5B-9C7D-1A2B3C4D5E6F"))
	c := parityContext(nil, nil, nil, nil, nil, &d)
	expectText(t, c, "{{$uuid}} {{$uuid}} {{$timestamp}} {{$isoTimestamp}}", "0b6f2c1e-3d8a-4e5b-9c7d-1a2b3c4d5e6f 0b6f2c1e-3d8a-4e5b-9c7d-1a2b3c4d5e6f 1765000000 2025-12-06T05:46:40Z")
	c = parityContext(nil, nil, nil, nil, nil, nil)
	expectText(t, c, "{{$uuid}}", "{{$uuid}}")
	r := c.Resolve("{{$nope}}", nil)
	if len(r.Problems) != 1 || r.Problems[0].Kind != UnknownDynamic {
		t.Fatal(r)
	}
}
func TestSecretDerivedValuesAreMaskedButSent(t *testing.T) {
	secret := literal("token", "")
	secret.ID = model.NewID()
	secret.Secret = true
	c := parityContext([]model.VariableBinding{secret, literal("auth", "Bearer {{token}}")}, nil, nil, nil, nil, nil)
	r := c.Resolve("{{auth}}", func(ref SecretRef) SecretLookup {
		if ref.Binding == secret.ID {
			return SecretLookup{Value: "s3cr3t"}
		}
		return SecretLookup{Missing: true}
	})
	if r.Text != "Bearer s3cr3t" || r.Display != "Bearer "+Mask || !r.ContainsSecret {
		t.Fatal(r)
	}
	r = c.Resolve("{{auth}}", func(SecretRef) SecretLookup { return SecretLookup{Hidden: true} })
	if strings.Contains(r.Text, "s3cr3t") || len(r.Problems) > 0 {
		t.Fatal(r)
	}
}
func TestSecretValuesAreNotExpandedFurther(t *testing.T) {
	expectText(t, parityContext([]model.VariableBinding{literal("x", "expanded")}, nil, nil, []Definition{{Name: "s", Value: "{{x}}", ValueKind: SecretTextValue, Enabled: true}}, nil, nil), "{{s}}", "{{x}}")
}
