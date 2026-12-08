import type { HTTPRequest, KeyValue } from "../mygo";

// The URL field's two-way logic, the same as internal/workspace/editor.go (DisplayURL, setDisplayURL), so
// an edit made while an earlier one is still on its way to Go starts from the right rows.

const blank = (row: KeyValue) => row.name === "" && row.value === "";

function cut(text: string, separator: string): [string, string, boolean] {
  const index = text.indexOf(separator);
  return index < 0 ? [text, "", false] : [text.slice(0, index), text.slice(index + separator.length), true];
}

function escapeQuery(text: string, isName: boolean): string {
  text = text.replaceAll("&", "%26").replaceAll("#", "%23");
  return isName ? text.replaceAll("=", "%3D") : text;
}

/** The URL with the enabled query rows appended, as the URL field shows it. */
export function displayURL(request: HTTPRequest): string {
  let [base, fragment, hasFragment] = cut(request.url, "#");
  const pairs = request.query
    .filter((row) => row.enabled && !blank(row))
    .map((row) => escapeQuery(row.name, true) + "=" + escapeQuery(row.value, false));
  if (pairs.length > 0) base += (base.includes("?") ? "&" : "?") + pairs.join("&");
  return hasFragment ? base + "#" + fragment : base;
}

function parseURL(text: string): [string, KeyValue[]] {
  const [withoutFragment, fragment, hasFragment] = cut(text, "#");
  let [url, query, hasQuery] = cut(withoutFragment, "?");
  if (hasFragment) url += "#" + fragment;
  const rows: KeyValue[] = [];
  if (hasQuery) {
    for (const pair of query.split("&")) {
      const [name, value] = cut(pair, "=");
      if (name !== "" || value !== "") rows.push({ name, value, enabled: true });
    }
  }
  return [url, rows];
}

/** Applies text typed in the URL field: enabled rows are replaced in order; disabled and blank rows stay. */
export function withDisplayURL(request: HTTPRequest, text: string): HTTPRequest {
  const [url, parsed] = parseURL(text);
  const rows: KeyValue[] = [];
  for (const row of request.query) {
    if (!row.enabled || blank(row)) rows.push(row);
    else if (parsed.length > 0) rows.push({ ...row, name: parsed[0]!.name, value: parsed[0]!.value }), parsed.shift();
  }
  return { ...request, url, query: [...rows, ...parsed] };
}
