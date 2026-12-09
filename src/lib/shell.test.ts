import { expect, test } from "vitest";
import { scanShell } from "./shell";

test("a generated command colors its options, quoted arguments and continuations", () => {
  const text = "curl -X 'POST' \\\n  --header 'it'\\''s' 'https://example.test/a-b'";
  const tokens = scanShell(text).map((t) => [text.slice(t.from, t.to), t.kind]);
  expect(tokens).toEqual([
    ["-X", "key"], ["'POST'", "string"], ["\\", "punctuation"],
    ["--header", "key"], ["'it'\\''s'", "string"], ["'https://example.test/a-b'", "string"],
  ]);
});
