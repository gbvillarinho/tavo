// Typing aids for the body editor, ported from the Swift app's CodeEditing: closing brackets and quotes,
// typing over a closer, deleting an empty pair, keeping and adding indentation on Return, and Tab /
// Shift-Tab indentation. Offsets are UTF-16 code units, as in JavaScript strings. Each function returns
// null when the keystroke should do what it normally does.

/** Replace [from, to) with `insert`, then select [anchor, head]. */
export interface CodeEdit {
  from: number;
  to: number;
  insert: string;
  anchor: number;
  head: number;
}

export interface Selection {
  from: number;
  to: number;
}

/** Two spaces, as the response's Pretty format uses. */
export const indentUnit = "  ";
const pairs: Record<string, string> = { "{": "}", "[": "]", "(": ")", '"': '"' };
const closers = new Set(Object.values(pairs));
/** A new pair opens only before these (or at the end), so typing in front of a word adds no closer. */
const closesBefore = new Set([" ", "\t", "\n", "\r", "}", "]", ")", ",", ":", ";"]);

/** The character (a whole code point) ending at `index`, or starting at it. */
function charBefore(text: string, index: number): string | undefined {
  if (index <= 0) return undefined;
  const low = text.charCodeAt(index - 1);
  if (low >= 0xdc00 && low <= 0xdfff && index >= 2) return text.slice(index - 2, index);
  return text[index - 1];
}

function charAt(text: string, index: number): string | undefined {
  return index >= 0 && index < text.length ? String.fromCodePoint(text.codePointAt(index)!) : undefined;
}

function lineStart(text: string, index: number): number {
  for (let i = index - 1; i >= 0; i--) if (text[i] === "\n" || text[i] === "\r") return i + 1;
  return 0;
}

const isWordCharacter = (c: string) => /[\p{L}\p{N}]/u.test(c);
const caret = (at: number) => ({ anchor: at, head: at });

export function insert(typed: string, text: string, selection: Selection): CodeEdit | null {
  if ([...typed].length !== 1) return null;
  const next = charAt(text, selection.to);
  const previous = charBefore(text, selection.from);

  const closer = pairs[typed];
  if (selection.to > selection.from && closer) {
    // Wrap the selection, keeping it selected.
    const selected = text.slice(selection.from, selection.to);
    return { from: selection.from, to: selection.to, insert: typed + selected + closer, anchor: selection.from + 1, head: selection.to + 1 };
  }
  if (selection.to > selection.from) return null;
  const at = selection.from;

  // Type over the closer that is already there.
  if (closers.has(typed) && next === typed && !(typed === '"' && previous === "\\")) {
    return { from: at, to: at, insert: "", ...caret(at + 1) };
  }
  if (closer && (next === undefined || closesBefore.has(next))) {
    // A quote after a word or a backslash is an apostrophe or an escape, not an opening quote.
    if (typed === '"' && previous !== undefined && (isWordCharacter(previous) || previous === "\\" || previous === '"')) return null;
    return { from: at, to: at, insert: typed + closer, ...caret(at + 1) };
  }
  // A closing bracket typed on an otherwise blank line goes back one level.
  if (typed === "}" || typed === "]") {
    const before = text.slice(lineStart(text, at), at);
    if (before.length > 0 && /^ +$/.test(before)) {
      const removed = Math.min(indentUnit.length, before.length);
      return { from: at - removed, to: at, insert: typed, ...caret(at - removed + 1) };
    }
  }
  return null;
}

export function newline(text: string, selection: Selection): CodeEdit {
  const line = lineStart(text, selection.from);
  const indent = /^[ \t]*/.exec(text.slice(line, selection.from))![0];
  const previous = [...text.slice(line, selection.from)].reverse().find((c) => c !== " " && c !== "\t");
  const next = charAt(text, selection.to);
  if (previous !== "{" && previous !== "[") {
    return { from: selection.from, to: selection.to, insert: "\n" + indent, ...caret(selection.from + 1 + indent.length) };
  }
  const inner = "\n" + indent + indentUnit;
  const cursor = caret(selection.from + inner.length);
  if (next === pairs[previous]) {
    // Between an empty pair: the closer goes on its own line, back at this line's indentation.
    return { from: selection.from, to: selection.to, insert: inner + "\n" + indent, ...cursor };
  }
  return { from: selection.from, to: selection.to, insert: inner, ...cursor };
}

export function deleteBackward(text: string, selection: Selection): CodeEdit | null {
  if (selection.to > selection.from || selection.from === 0) return null;
  const at = selection.from;
  const previous = charBefore(text, at);
  if (previous && pairs[previous] && charAt(text, at) === pairs[previous]) {
    return { from: at - 1, to: at + 1, insert: "", ...caret(at - 1) };
  }
  // In leading spaces, delete back to the previous indentation level.
  const before = text.slice(lineStart(text, at), at);
  if (before.length <= 1 || !/^ +$/.test(before)) return null;
  const removed = before.length % indentUnit.length === 0 ? indentUnit.length : before.length % indentUnit.length;
  return { from: at - removed, to: at, insert: "", ...caret(at - removed) };
}

/** Tab: one indentation unit at the cursor, or every selected line indented when the selection spans lines. */
export function indent(text: string, selection: Selection): CodeEdit {
  if (!text.slice(selection.from, selection.to).includes("\n")) {
    return { from: selection.from, to: selection.to, insert: indentUnit, ...caret(selection.from + indentUnit.length) };
  }
  return reindentLines(text, selection, (line) => indentUnit + line);
}

/** Shift-Tab: the lines touched by the selection go back one level. */
export function outdent(text: string, selection: Selection): CodeEdit {
  return reindentLines(text, selection, (line) => {
    const spaces = /^ */.exec(line)![0].length;
    if (spaces > 0) return line.slice(Math.min(spaces, indentUnit.length));
    return line.startsWith("\t") ? line.slice(1) : line;
  });
}

function reindentLines(text: string, selection: Selection, transform: (line: string) => string): CodeEdit {
  // A selection ending at the start of a line doesn't include that line.
  const end = selection.to > selection.from && text[selection.to - 1] === "\n" ? selection.to - 1 : selection.to;
  const start = lineStart(text, selection.from);
  let lineEnd = end;
  while (lineEnd < text.length && text[lineEnd] !== "\n") lineEnd++;
  const trailingNewline = lineEnd < text.length;
  const replaced = text.slice(start, lineEnd).split("\n").map(transform).join("\n");
  return {
    from: start,
    to: trailingNewline ? lineEnd + 1 : lineEnd,
    insert: replaced + (trailingNewline ? "\n" : ""),
    anchor: start,
    head: start + replaced.length,
  };
}

/**
 * The bracket just before the cursor (or else just after it) and its partner, for highlighting. Brackets in
 * strings don't count; strings end at the line, as the JSON coloring has them. Null without a partner.
 */
export function matchingBrackets(text: string, cursor: number): [number, number] | null {
  const targets = [cursor - 1, cursor].filter((i) => i >= 0 && i < text.length);
  const closerFor: Record<string, string> = { "{": "}", "[": "]", "(": ")" };
  const partner = new Map<number, number>();
  const open: number[] = [];
  let inString = false;
  let escaped = false;
  for (let index = 0; index < text.length; index++) {
    const c = text[index]!;
    if (inString) {
      if (escaped) escaped = false;
      else if (c === "\\") escaped = true;
      else if (c === '"' || c === "\n" || c === "\r") inString = false;
    } else if (c === '"') {
      inString = true;
    } else if (closerFor[c]) {
      open.push(index);
    } else if (open.length > 0 && closerFor[text[open.at(-1)!]!] === c) {
      const last = open.pop()!;
      if (targets.includes(last) || targets.includes(index)) {
        partner.set(last, index);
        partner.set(index, last);
      }
    }
  }
  const target = targets.find((t) => partner.has(t));
  if (target === undefined) return null;
  const other = partner.get(target)!;
  return [Math.min(target, other), Math.max(target, other)];
}
