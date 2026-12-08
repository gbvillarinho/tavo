import { describe, expect, test } from "vitest";
import { scanJSON } from "./json";

// Ported from the tokenization tests of AppTests/ResponsePreviewTests.swift.
describe("ResponsePreviewTests", () => {
  test("jsonTokensDistinguishKeysEscapesNumbersLiteralsAndBrackets", () => {
    const source = String.raw`{"name" : "a\\\"b", "list":[-1.5e2, "{x}"], "ready":true, "value":null}`;
    const tokens = scanJSON(source);
    // A key stops at its quote (the colon isn't colored), and brackets inside strings are part of the string.
    expect(tokens.map((t) => source.slice(t.from, t.to))).toEqual(
      ["{", '"name"', String.raw`"a\\\"b"`, '"list"', "[", "-1.5e2", '"{x}"', "]", '"ready"', "true", '"value"', "null", "}"],
    );
    expect(tokens.map((t) => t.kind)).toEqual(
      ["punctuation", "key", "string", "key", "punctuation", "number", "string", "punctuation", "key", "boolean", "key", "null", "punctuation"],
    );
  });

  test("aStrayQuoteOnlyAffectsItsOwnLine", () => {
    const source = '{\n  ä": "b",\n  "t": [1]\n}';
    const tokens = scanJSON(source).filter((t) => source.slice(t.from, t.to).includes("t") || t.kind === "number");
    expect(tokens.map((t) => source.slice(t.from, t.to))).toEqual(['"t"', "1"]);
    expect(tokens.map((t) => t.kind)).toEqual(["key", "number"]);
  });
});
