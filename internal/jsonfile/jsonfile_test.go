package jsonfile

import (
	"os"
	"slices"
	"testing"
)

// The Go writer produces exactly the bytes Swift's JSONEncoder wrote (testdata/swift-encoder.swift
// generated the fixture on macOS 26.5 with Swift 6.3), so files saved by either app never differ.
func TestMarshalMatchesSwiftEncoderBytes(t *testing.T) {
	want, err := os.ReadFile("testdata/swift-encoder.json")
	if err != nil {
		t.Fatal(err)
	}
	var chars []byte
	for c := byte(0); c < 0x20; c++ {
		chars = append(chars, c)
	}
	chars = append(chars, "\"\\/<>&'\u007f\u0080\u00a0\u00e9\U0001F600\u2028\u2029\ufeff"...)
	value := Object{
		"string":      string(chars),
		"emptyArray":  []any{},
		"emptyObject": Object{},
		"nested":      Object{"x": []any{}, "a": []any{1, 2}},
		"keys": Object{"b": 1, "B": 2, "a10": 3, "a9": 4, "_x": 5, "Z": 6, "ação": 7, "ab": 8, "aB": 9,
			"10AB": 10, "9F": 11},
		"flag":     true,
		"negative": -42,
		"objects":  []Object{{}, {"k": "v"}},
	}
	got, err := Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(want) {
		t.Errorf("bytes differ from Swift's JSONEncoder\n got: %q\nwant: %q", got, want)
	}
}

func TestParseThenMarshalKeepsCanonicalBytes(t *testing.T) {
	want, err := os.ReadFile("testdata/swift-encoder.json")
	if err != nil {
		t.Fatal(err)
	}
	parsed, err := Parse(want)
	if err != nil {
		t.Fatal(err)
	}
	got, err := Marshal(parsed)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(want) {
		t.Errorf("round trip changed bytes\n got: %q\nwant: %q", got, want)
	}
}

func TestParseRejectsTrailingContent(t *testing.T) {
	if _, err := Parse([]byte(`{"a": 1} {"b": 2}`)); err == nil {
		t.Error("expected an error for two top-level values")
	}
}

func TestUnknownKeyPaths(t *testing.T) {
	original, _ := Parse([]byte(`{"a": 1, "gone": 2, "nul": null, "o": {"x": 1, "y": 2}, "list": [{"k": 1, "extra": 2}]}`))
	known, _ := Parse([]byte(`{"a": 1, "o": {"x": 1}, "list": [{"k": 1}], "added": 3}`))
	got := UnknownKeyPaths(original, known)
	want := []string{"gone", "list[0].extra", "o.y"}
	if !slices.Equal(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
}
