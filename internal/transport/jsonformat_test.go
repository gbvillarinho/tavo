package transport

import "testing"

func TestKeepsKeyOrderNumbersAndEscapesExactly(t *testing.T) {
	body := `{"z":1,"a":[1.50,-2e10,12345678901234567890],"s":"a,b:{c}\"[d]\\","e":{},"l":[ ],"n":null,"t":true}`
	want := `{
  "z": 1,
  "a": [
    1.50,
    -2e10,
    12345678901234567890
  ],
  "s": "a,b:{c}\"[d]\\",
  "e": {},
  "l": [],
  "n": null,
  "t": true
}`
	if got, ok := PrettyJSON([]byte(body)); !ok || got != want {
		t.Fatal(ok, got)
	}
}

func TestTopLevelScalarIsAccepted(t *testing.T) {
	if got, ok := PrettyJSON([]byte(`"text"`)); !ok || got != `"text"` {
		t.Fatal(ok, got)
	}
}

// Invalid JSON is not prettified.
func TestInvalidJSON(t *testing.T) {
	for _, text := range []string{`{"a":1`, "{'a':1}", "<html></html>", ""} {
		if _, ok := PrettyJSON([]byte(text)); ok {
			t.Errorf("%q was accepted", text)
		}
	}
}
