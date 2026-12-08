import { autocompletion, type CompletionContext, type CompletionResult } from "@codemirror/autocomplete";
import { Facet, RangeSetBuilder } from "@codemirror/state";
import { Decoration, type DecorationSet, EditorView, ViewPlugin, type ViewUpdate } from "@codemirror/view";
import type { TokenInfo } from "../../mygo";

/** A {{name}} or {{$name}} reference, as internal/template parses it; `\{{` is a literal. */
export interface Reference {
  from: number;
  to: number;
  /** The variable name, or "$name" for a dynamic value: the key of EditorView.tokens. */
  name: string;
}

/** A variable name: a letter or _, then letters, digits, _, . or -. */
export const validName = (name: string) => /^[A-Za-z_][A-Za-z0-9_.-]*$/.test(name);

const pattern = /\\\{\{|\{\{(\$?)([A-Za-z_][A-Za-z0-9_.-]*)\}\}/g;

export function references(text: string, offset = 0): Reference[] {
  const found: Reference[] = [];
  for (const match of text.matchAll(pattern)) {
    if (match[0] === "\\{{") continue;
    found.push({ from: offset + match.index, to: offset + match.index + match[0].length, name: match[1]! + match[2]! });
  }
  return found;
}

export interface TemplateContext {
  tokens: Record<string, TokenInfo>;
  names: string[];
  /** Shows a reference's details (its value, source, and how to fix it). */
  open?: (name: string, anchor: DOMRect) => void;
}

/** What the window's request knows about its references; fields read it from here. */
export const templateContext = Facet.define<TemplateContext, TemplateContext>({
  combine: (values) => values[0] ?? { tokens: {}, names: [] },
});

function decorate(view: EditorView): DecorationSet {
  const { tokens } = view.state.facet(templateContext);
  const builder = new RangeSetBuilder<Decoration>();
  let done = 0;
  for (const { from, to } of view.visibleRanges) {
    const start = Math.max(done, view.state.doc.lineAt(from).from);
    const end = view.state.doc.lineAt(to).to;
    if (start > end) continue;
    for (const ref of references(view.state.sliceDoc(start, end), start)) {
      const info = tokens[ref.name];
      const status = info?.status ?? "resolved";
      builder.add(ref.from, ref.to, Decoration.mark({
        class: `cm-reference cm-reference-${status}`,
        attributes: { title: info?.summary ?? "", "data-reference": ref.name },
      }));
    }
    done = end;
  }
  return builder.finish();
}

const referenceHighlight = ViewPlugin.fromClass(
  class {
    decorations: DecorationSet;
    constructor(view: EditorView) {
      this.decorations = decorate(view);
    }
    update(update: ViewUpdate) {
      const contextChanged = update.startState.facet(templateContext) !== update.state.facet(templateContext);
      if (update.docChanged || update.viewportChanged || contextChanged) this.decorations = decorate(update.view);
    }
  },
  { decorations: (plugin) => plugin.decorations },
);

/** The reference the cursor is in, for keyboard access to its details. */
export function referenceAt(view: EditorView, position: number): Reference | undefined {
  const line = view.state.doc.lineAt(position);
  return references(line.text, line.from).find((ref) => ref.from <= position && position <= ref.to);
}

export function openReference(view: EditorView, ref: Reference) {
  const { open } = view.state.facet(templateContext);
  const start = view.coordsAtPos(ref.from);
  const end = view.coordsAtPos(ref.to, -1);
  if (!open || !start || !end) return false;
  open(ref.name, new DOMRect(start.left, start.top, Math.max(end.right - start.left, 1), start.bottom - start.top));
  return true;
}

/** Typing {{ offers the names this request can use; the closing braces are added unless already there. */
function complete(context: CompletionContext): CompletionResult | null {
  const before = context.matchBefore(/\{\{\$?[A-Za-z0-9_.-]*$/);
  if (!before) return null;
  const { names } = context.state.facet(templateContext);
  const closed = context.state.sliceDoc(context.pos, context.pos + 2) === "}}";
  return {
    from: before.from + 2,
    options: names.map((name) => ({ label: name, apply: closed ? name : name + "}}", type: name.startsWith("$") ? "constant" : "variable" })),
    validFor: /^\$?[A-Za-z0-9_.-]*$/,
  };
}

export const template = [
  referenceHighlight,
  autocompletion({ override: [complete], icons: false, closeOnBlur: true }),
  EditorView.domEventHandlers({
    click(event, view) {
      const element = (event.target as HTMLElement).closest("[data-reference]");
      if (!element || event.detail > 1) return false;
      const position = view.posAtDOM(element);
      const ref = referenceAt(view, position + 1);
      return ref ? openReference(view, ref) : false;
    },
  }),
];
