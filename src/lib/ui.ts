import { create } from "zustand";

// What only this page knows: which in-page dialog is open and where focus should go next. Everything
// about requests and collections is Go's (see store.ts).

export interface TextPromptRequest {
  title: string;
  label: string;
  initial: string;
  action: string;
  /** A short note under the field. */
  note?: string;
  /** A problem with the text, shown next to the field when it is submitted; "" when it is fine. */
  validate?: (text: string) => string | Promise<string>;
  onSubmit: (text: string) => void | Promise<void>;
}

export type Dialog =
  | { kind: "text"; request: TextPromptRequest }
  | { kind: "variables"; collection?: string }
  | { kind: "newEnvironment"; collection: string; onCreated: (id: string) => void }
  | { kind: "importVariables"; collection: string; environment?: string }
  | { kind: "snippet" }
  | { kind: "saveRequest" }
  | { kind: "newCollection" }
  | { kind: "moveTo"; collection: string; id: string }
  | { kind: "import"; source: import("../mygo").ImportSource; collection?: string }
  | { kind: "export"; collection: string; scope: import("../mygo").InterchangeScope; format?: import("../mygo").ExportFormat }
  | { kind: "createVariable"; value: string; replace: (name: string) => void };

interface UI {
  /** Open dialogs, the topmost last: a prompt can open over the variables dialog. */
  dialogs: Dialog[];
  /** Bumped to move focus to the URL field (a new request starts there). */
  focusURL: number;
  /** Bumped to move focus to the sidebar's selected row. */
  focusSidebar: number;
  /** A message for screen readers, read politely. */
  announcement: string;
  /** Whether the sidebar shows; read before the first paint, so a hidden one never flashes in. */
  sidebar: boolean;
}

const sidebarKey = "tavo.sidebar";

export const useUI = create<UI>(() => ({
  dialogs: [], focusURL: 0, focusSidebar: 0, announcement: "", sidebar: localStorage.getItem(sidebarKey) !== "hidden",
}));

export const toggleSidebar = () => {
  const sidebar = !useUI.getState().sidebar;
  localStorage.setItem(sidebarKey, sidebar ? "shown" : "hidden");
  useUI.setState({ sidebar });
};

export const openDialog = (dialog: Dialog) => useUI.setState((s) => ({ dialogs: [...s.dialogs, dialog] }));
/** Closes the topmost dialog. */
export const closeDialog = () => useUI.setState((s) => ({ dialogs: s.dialogs.slice(0, -1) }));
export const focusURL = () => useUI.setState((s) => ({ focusURL: s.focusURL + 1 }));
export const announce = (announcement: string) => {
  // Cleared first, so the same message is read again.
  useUI.setState({ announcement: "" });
  requestAnimationFrame(() => useUI.setState({ announcement }));
};
export const askText = (request: TextPromptRequest) => openDialog({ kind: "text", request });
