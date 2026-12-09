import { history, historyKeymap, defaultKeymap } from "@codemirror/commands";
import { highlightSelectionMatches, search, searchKeymap } from "@codemirror/search";
import { Compartment, EditorSelection, EditorState, type Extension, Prec, Transaction } from "@codemirror/state";
import {
  EditorView,
  drawSelection,
  highlightActiveLine,
  highlightActiveLineGutter,
  keymap,
  lineNumbers,
  placeholder as placeholderText,
} from "@codemirror/view";
import { useEffect, useRef } from "react";
import { System } from "../mygo";
import { act } from "../lib/store";
import { openDialog } from "../lib/ui";
import { handleMenuCommand } from "../lib/commands";
import { bodyLines, typingAids } from "../lib/editor/body";
import { jsonHighlight } from "../lib/editor/json";
import { type TemplateContext, openReference, referenceAt, template, templateContext } from "../lib/editor/template";

export type CodeFieldKind =
  /** One line: the URL and the key/value cells. Enter submits, Tab leaves. */
  | "line"
  /** The request body, with line numbers and, for JSON, colors and typing aids. */
  | "body"
  /** A response, read-only. */
  | "viewer";

interface Props {
  kind: CodeFieldKind;
  value: string;
  onChange?: (text: string) => void;
  /** The accessible name; a visible label is the caller's. */
  label: string;
  placeholder?: string;
  json?: boolean;
  wrap?: boolean;
  /** References ({{name}}) are colored and completed from this. */
  context?: TemplateContext;
  onSubmit?: () => void;
  /** Pasted text; return true when it was used, so it is not inserted. */
  onPaste?: (text: string) => boolean;
  onFocusChange?: (focused: boolean) => void;
  /** Runs before the field's own Undo (keyboard or Edit menu); return true when it undid something. */
  onUndo?: () => boolean;
  className?: string;
  describedBy?: string;
  /** Set to focus the field once (a new request focuses its URL). */
  autoFocus?: boolean;
  viewRef?: React.MutableRefObject<EditorView | null>;
}

/** Pasted or dropped line breaks become spaces, as in a text field (same length, so positions hold). */
const lineOnly = EditorState.transactionFilter.of((tr) => {
  if (!tr.docChanged || tr.newDoc.lines === 1) return tr;
  const changes: { from: number; to: number; insert: string }[] = [];
  tr.changes.iterChanges((from, to, _fromB, _toB, inserted) => {
    changes.push({ from, to, insert: inserted.toString().replace(/\n/g, " ") });
  });
  return { changes, selection: tr.selection, scrollIntoView: tr.scrollIntoView, userEvent: tr.annotation(Transaction.userEvent) };
});

/**
 * The native menu of an editable field: the system's Cut, Copy and Paste, and Create Variable from
 * Selection, which names the selected text as a variable and puts {{name}} in its place.
 */
async function editMenu(v: EditorView) {
  const { from, to } = v.state.selection.main;
  const selected = v.state.sliceDoc(from, to);
  const choice = await act(() => System.contextMenu([
    { id: "cut", label: "Cut", role: "cut" },
    { id: "copy", label: "Copy", role: "copy" },
    { id: "paste", label: "Paste", role: "paste" },
    { id: "-", label: "", separator: true },
    { id: "create", label: "Create Variable from Selection…", disabled: !selected || selected.includes("\n") },
  ]));
  if (choice !== "create") return;
  openDialog({
    kind: "createVariable",
    value: selected,
    replace: (name) => {
      // The text may have changed meanwhile: replace only if the selection still holds the value.
      if (v.state.sliceDoc(from, to) === selected) v.dispatch({ changes: { from, to, insert: `{{${name}}}` } });
    },
  });
}

/** CodeMirror for the request's text: one place for how fields look, type and announce themselves. */
export function CodeField(props: Props) {
  const host = useRef<HTMLDivElement>(null);
  const view = useRef<EditorView | null>(null);
  const latest = useRef(props);
  latest.current = props;
  /** Set while a value from outside is applied, so it isn't reported back as typing. */
  const applying = useRef(false);
  const compartments = useRef({ context: new Compartment(), mode: new Compartment(), wrap: new Compartment(), lines: new Compartment(), editable: new Compartment() });

  const mode = (json: boolean | undefined): Extension => (props.kind === "line" ? [] : json ? [jsonHighlight, props.kind === "body" ? typingAids() : []] : []);

  useEffect(() => {
    const { kind } = latest.current;
    const c = compartments.current;
    const extensions: Extension[] = [
      c.context.of(templateContext.of(latest.current.context ?? { tokens: {}, names: [] })),
      c.mode.of(mode(latest.current.json)),
      c.wrap.of(kind === "line" || latest.current.wrap ? EditorView.lineWrapping : []),
      c.lines.of(kind === "line" ? [] : bodyLines(latest.current.value)),
      drawSelection(),
      EditorView.contentAttributes.of({
        "aria-label": latest.current.label,
        ...(latest.current.describedBy ? { "aria-describedby": latest.current.describedBy } : {}),
        ...(kind === "line" ? { "aria-multiline": "false" } : {}),
        spellcheck: "false",
        autocorrect: "off",
        autocapitalize: "off",
      }),
      EditorView.updateListener.of((update) => {
        if (update.docChanged && !applying.current) latest.current.onChange?.(update.state.sliceDoc());
        if (update.focusChanged) latest.current.onFocusChange?.(update.view.hasFocus);
      }),
      Prec.highest(keymap.of([{ key: "Mod-z", run: () => latest.current.onUndo?.() ?? false }])),
      Prec.highest(EditorView.domEventHandlers({
        beforeinput(event) {
          if (event.inputType !== "historyUndo" || !latest.current.onUndo?.()) return false;
          event.preventDefault();
          return true;
        },
      })),
      EditorView.domEventHandlers({
        paste(event) {
          const text = event.clipboardData?.getData("text/plain");
          if (text && latest.current.onPaste?.(text)) {
            event.preventDefault();
            return true;
          }
          return false;
        },
      }),
    ];
    if (kind === "viewer") {
      extensions.push(
        EditorState.readOnly.of(true),
        lineNumbers(),
        highlightActiveLineGutter(),
        search({ top: true }),
        highlightSelectionMatches(),
        keymap.of([...searchKeymap, ...defaultKeymap]),
      );
    } else {
      extensions.push(
        history(),
        template,
        keymap.of([
          {
            // The keyboard way to a reference's details: Mod-I (as in "info") with the cursor in it.
            key: "Mod-i",
            run: (v) => {
              const ref = referenceAt(v, v.state.selection.main.head);
              return ref ? openReference(v, ref) : false;
            },
          },
          // WebKit keeps ⌘↩ from reaching the Send menu item while a text field has focus.
          { key: "Mod-Enter", run: () => (handleMenuCommand("send"), true) },
          ...historyKeymap,
          ...defaultKeymap,
        ]),
        placeholderText(latest.current.placeholder ?? ""),
        EditorView.domEventHandlers({
          contextmenu(event, v) {
            event.preventDefault();
            void editMenu(v);
            return true;
          },
        }),
      );
      if (kind === "line") {
        extensions.push(
          lineOnly,
          keymap.of([{ key: "Enter", run: () => (latest.current.onSubmit?.(), true) }]),
        );
      } else {
        extensions.push(lineNumbers(), highlightActiveLine(), highlightActiveLineGutter());
      }
    }
    const created = new EditorView({
      parent: host.current!,
      state: EditorState.create({ doc: latest.current.value, extensions }),
    });
    view.current = created;
    if (latest.current.viewRef) latest.current.viewRef.current = created;
    if (latest.current.autoFocus) created.focus();
    return () => {
      created.destroy();
      view.current = null;
    };
    // The field is built once; the props below are applied to it as they change.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [props.kind]);

  // A value from outside (another window, the params table, Go) replaces the text; what was just typed
  // is already the value, so typing is never rewritten under the cursor.
  useEffect(() => {
    const v = view.current;
    if (!v) return;
    if (v.state.sliceDoc() === props.value) return;
    applying.current = true;
    try {
      // The line separator first, so the new text is split by its own.
      if (props.kind !== "line") v.dispatch({ effects: compartments.current.lines.reconfigure(bodyLines(props.value)) });
      const head = v.state.selection.main.head;
      v.dispatch({ changes: { from: 0, to: v.state.doc.length, insert: props.value } });
      v.dispatch({ selection: EditorSelection.cursor(Math.min(head, v.state.doc.length)) });
    } finally {
      applying.current = false;
    }
  }, [props.value, props.kind]);

  useEffect(() => {
    view.current?.dispatch({ effects: compartments.current.context.reconfigure(templateContext.of(props.context ?? { tokens: {}, names: [] })) });
  }, [props.context]);

  useEffect(() => {
    view.current?.dispatch({ effects: compartments.current.mode.reconfigure(mode(props.json)) });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [props.json]);

  useEffect(() => {
    if (props.kind === "line") return;
    view.current?.dispatch({ effects: compartments.current.wrap.reconfigure(props.wrap ? EditorView.lineWrapping : []) });
  }, [props.wrap, props.kind]);

  return <div ref={host} className={`code-field code-field-${props.kind} ${props.className ?? ""}`} />;
}
