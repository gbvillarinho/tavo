import { describe, expect, test } from "vitest";
import { lineNumber } from "./body";
import { type CodeEdit, deleteBackward, indent, insert, matchingBrackets, newline, outdent, type Selection } from "./codeEditing";

// Ported from AppTests/CodeEditingTests.swift: text with `|` marking the cursor (or `|…|` the selection).
function split(marked: string): [string, Selection] {
  const parts = marked.split("|");
  const from = parts[0]!.length;
  return [parts.join(""), { from, to: parts.length === 3 ? from + parts[1]!.length : from }];
}

function result(marked: string, edit: (text: string, selection: Selection) => CodeEdit | null): string | null {
  const [text, selection] = split(marked);
  const change = edit(text, selection);
  if (!change) return null;
  const edited = text.slice(0, change.from) + change.insert + text.slice(change.to);
  const [start, end] = [Math.min(change.anchor, change.head), Math.max(change.anchor, change.head)];
  if (start === end) return edited.slice(0, end) + "|" + edited.slice(end);
  return edited.slice(0, start) + "|" + edited.slice(start, end) + "|" + edited.slice(end);
}

const typing = (character: string, marked: string) => result(marked, (text, selection) => insert(character, text, selection));

/** The cursor is `|`; the text with the two matched brackets wrapped in `‹›`, or null. */
function matched(marked: string): string | null {
  const [text, { from }] = split(marked);
  const pair = matchingBrackets(text, from);
  if (!pair) return null;
  const [open, close] = pair;
  return text.slice(0, open) + "‹" + text[open] + "›" + text.slice(open + 1, close) + "‹" + text[close] + "›" + text.slice(close + 1);
}

describe("CodeEditingTests", () => {
  test("openingBracketsAndQuotesCloseThemselves", () => {
    expect(typing("{", "|")).toBe("{|}");
    expect(typing("[", '{"a": |}')).toBe('{"a": [|]}');
    expect(typing('"', "{|}")).toBe('{"|"}');
    // Before a line break too, not only at the end of the text.
    expect(typing("{", "|\n}")).toBe("{|}\n}");
    expect(typing('"', "{\n  |\n}")).toBe('{\n  "|"\n}');
    expect(typing("[", "|\r\n")).toBe("[|]\r\n");
    // Two braces make a variable reference, closed as well, also inside a string.
    expect(typing("{", "{|}")).toBe("{{|}}");
    expect(typing("{", '"{|}"')).toBe('"{{|}}"');
  });

  test("noCloserBeforeAWordOrForAnApostropheOrEscape", () => {
    expect(typing("{", "|abc")).toBeNull();
    expect(typing('"', "it|")).toBeNull();
    expect(typing('"', "\\|")).toBeNull();
  });

  test("typingAClosingCharacterSkipsTheOneAlreadyThere", () => {
    expect(typing("}", "{|}")).toBe("{}|");
    expect(typing('"', '"abc|"')).toBe('"abc"|');
    expect(typing('"', '"a\\|"')).toBeNull();
  });

  test("aSelectionIsWrappedAndStaysSelected", () => {
    expect(typing('"', "|abc|")).toBe('"|abc|"');
    expect(typing("[", "|1, 2|")).toBe("[|1, 2|]");
  });

  test("aClosingBracketOnABlankLineGoesBackOneLevel", () => {
    expect(typing("}", '{\n  "a": 1\n  |')).toBe('{\n  "a": 1\n}|');
    expect(typing("]", "  [\n    1\n    |")).toBe("  [\n    1\n  ]|");
  });

  test("returnKeepsIndentationAndOpensEmptyPairs", () => {
    expect(result("{|}", newline)).toBe("{\n  |\n}");
    expect(result('  "a": [|]', newline)).toBe('  "a": [\n    |\n  ]');
    expect(result("{|", newline)).toBe("{\n  |");
    expect(result('  "a": 1,|', newline)).toBe('  "a": 1,\n  |');
    expect(result('  "a": |1|', newline)).toBe('  "a": \n  |');
  });

  test("backspaceRemovesAnEmptyPairAndOneIndentationLevel", () => {
    expect(result("{|}", deleteBackward)).toBe("|");
    expect(result('["|"]', deleteBackward)).toBe("[|]");
    expect(result("{\n    |", deleteBackward)).toBe("{\n  |");
    expect(result("{\n   |", deleteBackward)).toBe("{\n  |");
    expect(result("ab|", deleteBackward)).toBeNull();
  });

  test("tabIndentsAndShiftTabOutdentsSelectedLines", () => {
    expect(result("a|", indent)).toBe("a  |");
    expect(result("|a\nb|\nc", indent)).toBe("|  a\n  b|\nc");
    expect(result("|    a\n  b\n|c", outdent)).toBe("|  a\nb|\nc");
    expect(result("x|", outdent)).toBe("|x|");
  });

  test("theBracketAtTheCursorIsMatchedWithItsPartner", () => {
    expect(matched('{"a": [1, 2]|}')).toBe('{"a": ‹[›1, 2‹]›}');
    expect(matched('|{"a": [1]}')).toBe('‹{›"a": [1]‹}›');
    // Before the cursor wins over after it.
    expect(matched("[]|{}")).toBe("‹[›‹]›{}");
    // Brackets in strings are not counted, and a string ends at the line.
    expect(matched('{"x": "}"|}')).toBe('‹{›"x": "}"‹}›');
    expect(matched('{"a\n[|]')).toBe('{"a\n‹[›‹]›');
    expect(matched('{"a": 1|')).toBeNull();
    expect(matched("{|")).toBeNull();
    expect(matched("ab|c")).toBeNull();
  });

  test("lineNumbersCountEveryKindOfLineBreak", () => {
    expect(lineNumber("", 0)).toBe(1);
    expect(lineNumber("a\nb\r\nc\rd", 8)).toBe(4);
    expect(lineNumber("a\r\nb", 2)).toBe(2);
    expect(lineNumber("a\nb", 1)).toBe(1);
  });
});
