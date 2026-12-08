import { EditorSelection, EditorState, type Extension, Prec, RangeSetBuilder, StateField } from "@codemirror/state";
import { Decoration, type DecorationSet, EditorView, keymap } from "@codemirror/view";
import { type CodeEdit, deleteBackward, indent, insert, matchingBrackets, newline, outdent } from "./codeEditing";

// The body editor's typing aids (CodeEditing) wired into CodeMirror, plus its line handling.

/**
 * The line separator the body keeps, so editing never rewrites its line breaks: the one it uses throughout.
 * Undefined for text that mixes them; CodeMirror then splits on every kind, so the line numbers count
 * every break, and an edit writes them back as "\n" (the editor says so).
 */
export function lineSeparatorFor(text: string): string | undefined {
  const crlf = (text.match(/\r\n/g) ?? []).length;
  const cr = (text.match(/\r/g) ?? []).length - crlf;
  const lf = (text.match(/\n/g) ?? []).length - crlf;
  if (crlf > 0 && cr === 0 && lf === 0) return "\r\n";
  if (cr > 0 && crlf === 0 && lf === 0) return "\r";
  if (crlf === 0 && cr === 0) return "\n";
  return undefined;
}

export const mixesLineBreaks = (text: string) => lineSeparatorFor(text) === undefined;

export function bodyLines(text: string): Extension {
  const separator = lineSeparatorFor(text);
  return separator ? EditorState.lineSeparator.of(separator) : [];
}

/** The number of the line holding `offset` of `text`, as the body editor numbers them. */
export function lineNumber(text: string, offset: number): number {
  const state = EditorState.create({ doc: text, extensions: bodyLines(text) });
  // A document counts each line break as one position.
  const position = text.slice(0, offset).replace(/\r\n?/g, "\n").length;
  return state.doc.lineAt(Math.min(position, state.doc.length)).number;
}

/** The document with "\n" breaks, the text CodeEditing reads: its offsets are the document's. */
const plain = (view: EditorView) => view.state.doc.toString();
const range = (view: EditorView) => ({ from: view.state.selection.main.from, to: view.state.selection.main.to });

export function apply(view: EditorView, edit: CodeEdit | null, userEvent = "input"): boolean {
  if (!edit) return false;
  view.dispatch({
    changes: edit.from !== edit.to || edit.insert ? { from: edit.from, to: edit.to, insert: edit.insert } : undefined,
    selection: EditorSelection.single(edit.anchor, edit.head),
    scrollIntoView: true,
    userEvent,
  });
  return true;
}

/**
 * A dead-key quote (Brazilian, US International) arrives composed with the next key, as `"` or `"n`.
 * Each character is typed again as if typed alone, so the quote pairs and types over like a typed one.
 * Other compositions (ä, ã, é) are left to the input method.
 */
export function retypeComposedQuote(view: EditorView, from: number, composed: string): boolean {
  if (!composed.startsWith('"') || [...composed].length > 2) return false;
  if (view.state.sliceDoc(from, from + composed.length) !== composed) return false;
  view.dispatch({ changes: { from, to: from + composed.length }, selection: EditorSelection.cursor(from), userEvent: "input.type" });
  for (const character of composed) {
    if (!apply(view, insert(character, plain(view), range(view)), "input.type")) {
      const at = view.state.selection.main;
      view.dispatch({ changes: { from: at.from, to: at.to, insert: character }, selection: EditorSelection.cursor(at.from + character.length), userEvent: "input.type" });
    }
  }
  return true;
}

function compositionAids(): Extension {
  let start = -1;
  return EditorView.domEventHandlers({
    compositionstart(_event, view) {
      start = view.state.selection.main.from;
    },
    compositionend(event, view) {
      const from = start;
      start = -1;
      // After CodeMirror has read the composed text into the document.
      if (from >= 0 && event.data) setTimeout(() => retypeComposedQuote(view, from, event.data), 0);
    },
  });
}

const bracketMark = Decoration.mark({ class: "cm-bracket-match" });

/** The bracket at the cursor and its partner, highlighted. */
const matchedBrackets = StateField.define<DecorationSet>({
  create: () => Decoration.none,
  update(_value, tr) {
    const { main } = tr.state.selection;
    const builder = new RangeSetBuilder<Decoration>();
    const pair = main.empty ? matchingBrackets(tr.state.doc.toString(), main.head) : null;
    if (pair) {
      builder.add(pair[0], pair[0] + 1, bracketMark);
      builder.add(pair[1], pair[1] + 1, bracketMark);
    }
    return builder.finish();
  },
  provide: (field) => EditorView.decorations.from(field),
});

/** Brackets and quotes close themselves, Return keeps indentation, Tab indents, Shift-Tab outdents. */
export function typingAids(): Extension {
  return [
    EditorView.inputHandler.of((view, from, to, text) => {
      // Not while composing: changing the text would drop the composition.
      if (view.composing || from !== view.state.selection.main.from || to !== view.state.selection.main.to) return false;
      return apply(view, insert(text, plain(view), { from, to }), "input.type");
    }),
    Prec.high(
      keymap.of([
        { key: "Enter", run: (view) => apply(view, newline(plain(view), range(view)), "input") },
        { key: "Backspace", run: (view) => apply(view, deleteBackward(plain(view), range(view)), "delete.backward") },
        { key: "Tab", run: (view) => apply(view, indent(plain(view), range(view)), "input.indent") },
        { key: "Shift-Tab", run: (view) => apply(view, outdent(plain(view), range(view)), "input.indent") },
      ]),
    ),
    compositionAids(),
    matchedBrackets,
  ];
}
