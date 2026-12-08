import { isMyGo, runtime } from "mygo-runtime";

const platform = isMyGo() ? runtime().platform : navigator.platform.startsWith("Mac") ? "darwin" : "linux";
export const isMac = platform === "darwin";

const macSymbols: Record<string, string> = { Mod: "⌘", Alt: "⌥", Shift: "⇧", Enter: "↩", Ctrl: "⌃" };

/** A shortcut as the menus name it: "Mod+Shift+T" is ⇧⌘T on macOS and Ctrl+Shift+T elsewhere. */
export function shortcut(keys: string): string {
  const parts = keys.split("+");
  if (!isMac) return parts.map((p) => (p === "Mod" ? "Ctrl" : p)).join("+");
  // macOS orders modifiers ⌃⌥⇧⌘.
  const order = ["Ctrl", "Alt", "Shift", "Mod"];
  const modifiers = parts.slice(0, -1).sort((a, b) => order.indexOf(a) - order.indexOf(b));
  return [...modifiers, parts.at(-1)!].map((p) => macSymbols[p] ?? p).join("");
}

/** Where files go, in the words of each system. */
export const fileManager = isMac ? "Finder" : platform === "win32" ? "File Explorer" : "File Manager";

/** Where secret values are kept, in the words of each system. */
export const credentialStore = isMac ? "Keychain" : platform === "win32" ? "Credential Manager" : "keyring";

/** "this Mac" on macOS, "this computer" elsewhere. */
export const thisComputer = isMac ? "this Mac" : "this computer";

/** Where deleted files go. */
export const trashName = platform === "win32" ? "Recycle Bin" : "Trash";
