import { RangeSetBuilder } from "@codemirror/state";
import { Decoration, type DecorationSet, EditorView, ViewPlugin, type ViewUpdate } from "@codemirror/view";

export type JSONTokenKind = "key" | "string" | "number" | "boolean" | "null" | "punctuation";

export interface JSONToken {
  from: number;
  to: number;
  kind: JSONTokenKind;
}

// Strings come first, so brackets inside them are part of the string. A string ends at the line, as in
// JSON, so a quote still being typed (or a stray one) can't recolor the lines after it.
const pattern = /"(?:\\.|[^"\\\r\n])*"(\s*:)?|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?|\b(?:true|false|null)\b|[{}[\]]/g;

/** JSON tokens, as the Swift app's JSONToken.scan: a key's range stops at its closing quote. */
export function scanJSON(text: string, offset = 0): JSONToken[] {
  const tokens: JSONToken[] = [];
  for (const match of text.matchAll(pattern)) {
    const value = match[0];
    const from = offset + match.index;
    let kind: JSONTokenKind;
    let to = from + value.length;
    if (value.startsWith('"')) {
      kind = match[1] ? "key" : "string";
      if (match[1]) to -= match[1].length;
    } else if (value === "true" || value === "false") kind = "boolean";
    else if (value === "null") kind = "null";
    else if ("{}[]".includes(value)) kind = "punctuation";
    else kind = "number";
    tokens.push({ from, to, kind });
  }
  return tokens;
}

const marks: Record<JSONTokenKind, Decoration> = {
  key: Decoration.mark({ class: "tok-key" }),
  string: Decoration.mark({ class: "tok-string" }),
  number: Decoration.mark({ class: "tok-key" }),
  boolean: Decoration.mark({ class: "tok-key" }),
  null: Decoration.mark({ class: "tok-null" }),
  punctuation: Decoration.mark({ class: "tok-punctuation" }),
};

/** Colors only the visible lines, so a multi-megabyte response costs what the screen shows. */
function decorate(view: EditorView): DecorationSet {
  const builder = new RangeSetBuilder<Decoration>();
  let done = 0;
  for (const { from, to } of view.visibleRanges) {
    const start = Math.max(done, view.state.doc.lineAt(from).from);
    const end = view.state.doc.lineAt(to).to;
    if (start >= end) continue;
    for (const token of scanJSON(view.state.sliceDoc(start, end), start)) builder.add(token.from, token.to, marks[token.kind]);
    done = end;
  }
  return builder.finish();
}

export const jsonHighlight = ViewPlugin.fromClass(
  class {
    decorations: DecorationSet;
    constructor(view: EditorView) {
      this.decorations = decorate(view);
    }
    update(update: ViewUpdate) {
      if (update.docChanged || update.viewportChanged) this.decorations = decorate(update.view);
    }
  },
  { decorations: (plugin) => plugin.decorations },
);
