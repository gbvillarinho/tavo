package variables

import (
	"github.com/gbvillarinho/tavo/internal/model"
	"testing"
	"time"
)

func TestProblemDescriptions(t *testing.T) {
	cases := []struct {
		p    Problem
		want string
	}{
		{Problem{Kind: Undefined, Name: "host"}, "{{host}} is not defined in the selected environment, the collection or the global variables."},
		{Problem{Kind: Disabled, Name: "host"}, "{{host}} is defined but disabled."},
		{Problem{Kind: SecretMissing, Name: "token", Source: Source{Kind: SourceEnvironment, Name: "Staging"}}, "{{token}} is a secret (environment “staging”) with no value on this Mac."},
		{Problem{Kind: SecretUnavailable, Name: "token", Detail: "locked"}, "{{token}} could not be read from the Keychain: locked"},
		{Problem{Kind: Cycle, Cycle: []string{"a", "b", "a"}}, "Variables refer to each other in a loop: {{a}} → {{b}} → {{a}}."},
		{Problem{Kind: TooDeep, Name: "a"}, "{{a}} nests more than 32 levels of variables."},
		{Problem{Kind: TooLarge, Name: "a"}, "{{a}} expands to more than 1 MiB."},
		{Problem{Kind: UnknownDynamic, Name: "foo"}, "{{$foo}} is not a dynamic value. Use {{$uuid}}, {{$timestamp}} or {{$isoTimestamp}}."},
		{Problem{Kind: EnvironmentMissing}, "The selected environment no longer exists. Choose another environment."},
	}
	for _, tc := range cases {
		if got := tc.p.Error(); got != tc.want {
			t.Errorf("got %q want %q", got, tc.want)
		}
	}
}

func TestNewDynamicValues(t *testing.T) {
	id := model.MustParseID("0B6F2C1E-3D8A-4E5B-9C7D-1A2B3C4D5E6F")
	got := NewDynamicValues(time.Unix(1765000000, 500), id)
	if got.UUID != "0b6f2c1e-3d8a-4e5b-9c7d-1a2b3c4d5e6f" || got.Timestamp != "1765000000" || got.ISOTimestamp != "2025-12-06T05:46:40Z" {
		t.Fatal(got)
	}
}
