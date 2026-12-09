// Colors for a generated shell command, as the Swift app's ShellToken: options in the key color, quoted
// arguments in the string color, line continuations dimmed. Only for the commands Tavo writes, whose
// arguments are all single-quoted.

export type ShellTokenKind = "key" | "string" | "punctuation";

// A quoted argument may contain '\'' (an escaped quote), which joins two quoted runs.
const pattern = /'[^']*'(?:\\''[^']*')*|(?<=\s)--?[A-Za-z][A-Za-z-]*|\\$/gm;

export function scanShell(text: string): { from: number; to: number; kind: ShellTokenKind }[] {
  return [...text.matchAll(pattern)].map((match) => ({
    from: match.index,
    to: match.index + match[0].length,
    kind: match[0].startsWith("'") ? "string" : match[0] === "\\" ? "punctuation" : "key",
  }));
}
