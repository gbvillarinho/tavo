// @vitest-environment jsdom
import { defaultKeymap, history, historyKeymap, undo } from "@codemirror/commands";
import { EditorSelection, EditorState } from "@codemirror/state";
import { EditorView, keymap, runScopeHandlers } from "@codemirror/view";
import { afterEach, describe, expect, test } from "vitest";
import { retypeComposedQuote, typingAids } from "./body";

// Ported from AppTests/BodyEditorTypingTests.swift: types into a real body editor (CodeMirror with the body
// field's typing aids, history and keymaps), key by key, the way the browser delivers input.
let view: EditorView;
afterEach(() => view?.destroy());

function editor() {
  view = new EditorView({
    parent: document.body,
    state: EditorState.create({ extensions: [history(), typingAids(), keymap.of([...historyKeymap, ...defaultKeymap])] }),
  });
  return view;
}

const keys: Record<string, string> = { "\n": "Enter", "\b": "Backspace", "\t": "Tab" };

function type(characters: string) {
  for (const character of characters) {
    const key = keys[character];
    if (key) {
      runScopeHandlers(view, new KeyboardEvent("keydown", { key }), "editor");
      continue;
    }
    const { from, to } = view.state.selection.main;
    const insert = () => view.state.update({ changes: { from, to, insert: character }, selection: EditorSelection.cursor(from + character.length), userEvent: "input.type" });
    if (!view.state.facet(EditorView.inputHandler).some((handler) => handler(view, from, to, character, insert))) view.dispatch(insert());
  }
}

/** A dead key (US International `"`), resolved by the next key into `composed`, as the input method delivers it. */
function typeDeadKey(composed: string) {
  const { from } = view.state.selection.main;
  view.dispatch({ changes: { from, insert: composed }, selection: EditorSelection.cursor(from + composed.length), userEvent: "input.type.compose" });
  retypeComposedQuote(view, from, composed);
}

/** The text with `|` at the cursor. */
function marked() {
  const text = view.state.doc.toString();
  const at = view.state.selection.main.head;
  return text.slice(0, at) + "|" + text.slice(at);
}

describe("BodyEditorTypingTests", () => {
  test("typingAnObjectKeepsEveryCharacterAndTheCursor", () => {
    editor();
    // Typed as a person would with the closers that appear: each closing character types over its pair.
    type('{\n"name": "Ada",\n"tags": ["a", "b"]');
    expect(marked()).toBe('{\n  "name": "Ada",\n  "tags": ["a", "b"]|\n}');
  });

  test("quotesStayOnTheirLine", () => {
    editor();
    type('{\n"');
    expect(marked()).toBe('{\n  "|"\n}');
    type('id"');
    expect(marked()).toBe('{\n  "id"|\n}');
  });

  // Brazilian and US International: `"` waits for the next key and arrives composed with it.
  test("deadKeyQuotesPairAndTypeOverLikeTypedOnes", () => {
    editor();
    type("{\n");
    typeDeadKey('"n');
    expect(marked()).toBe('{\n  "n|"\n}');
    type("ame");
    typeDeadKey('"');
    expect(marked()).toBe('{\n  "name"|\n}');
    type(": ");
    typeDeadKey('"');
    expect(marked()).toBe('{\n  "name": "|"\n}');
  });

  test("deadKeyLettersAreLeftToTheInputMethod", () => {
    editor();
    type('{"');
    typeDeadKey("ä");
    expect(marked()).toBe('{"ä|"}');
  });

  test("bracesSurviveFastEditsAndUndo", () => {
    editor();
    type("{");
    expect(marked()).toBe("{|}");
    type("\n");
    expect(marked()).toBe("{\n  |\n}");
    // One indentation level, the line break, then the brace: the closer stays.
    type("\b\b\b");
    expect(marked()).toBe("|\n}");
    undo(view);
    expect(view.state.doc.toString()).toContain("{");
  });

  test("bracesTypedInsideAStringAddNothingElse", () => {
    editor();
    // Before a quote nothing is added: `{{` there starts a reference, which completion closes.
    type('{"url": "{{');
    expect(marked()).toBe('{"url": "{{|"}');
  });
});
