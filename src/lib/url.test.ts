import { describe, expect, test } from "vitest";
import type { HTTPRequest, KeyValue } from "../mygo";
import { displayURL, withDisplayURL } from "./url";

// url.ts mirrors internal/workspace/editor.go (DisplayURL, setDisplayURL); these are the Go tests' cases.
const row = (name: string, value: string, enabled = true): KeyValue => ({ name, value, enabled });
const request = (url: string, query: KeyValue[]) => ({ method: "GET", url, query, headers: [] }) as unknown as HTTPRequest;

describe("url", () => {
  test("disabled and blank rows survive editing the URL", () => {
    const debug = row("debug", "1", false);
    const edited = withDisplayURL(request("", [debug, row("a", "1"), row("", "")]), "http://h/p?a=2&b=3");
    expect(edited.url).toBe("http://h/p");
    expect(edited.query).toEqual([debug, row("a", "2"), row("", ""), row("b", "3")]);
    expect(displayURL(edited)).toBe("http://h/p?a=2&b=3");
  });

  test("a stored URL that already has a query keeps its rows", () => {
    expect(displayURL(request("http://h/p?x=1", [row("a", "2")]))).toBe("http://h/p?x=1&a=2");
  });

  test("rows are shown escaped as they send, and read back the same", () => {
    const shown = displayURL(request("http://h/search", [row("q", "R&D #1"), row("a=b", "c")]));
    expect(shown).toBe("http://h/search?q=R%26D %231&a%3Db=c");
  });

  test("the fragment stays after the query", () => {
    const edited = withDisplayURL(request("", []), "http://h/p?a=1#top");
    expect(edited.url).toBe("http://h/p#top");
    expect(edited.query).toEqual([row("a", "1")]);
    expect(displayURL(edited)).toBe("http://h/p?a=1#top");
  });

  test("a name without a value is kept as typed", () => {
    const edited = withDisplayURL(request("", []), "https://example.test/a?flag");
    expect(edited.query).toEqual([row("flag", "")]);
    expect(displayURL({ ...edited, query: [row("flag", "1")] })).toBe("https://example.test/a?flag=1");
  });
});
