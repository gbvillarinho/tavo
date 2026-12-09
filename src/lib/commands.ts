import { Interchange, Library, Requests, Session, System, type Item } from "../mygo";
import { collectionOf, parentOf } from "./tree";
import { act, useStore, windowID, zeroID } from "./store";
import { askText, focusURL, openDialog, toggleSidebar, useUI } from "./ui";

// What the menus (and so every shortcut) and the window's buttons do. Each runs on menuCommand only;
// nothing here listens to keydown, which would run a shortcut twice.

const view = () => useStore.getState().view;

export async function newRequest() {
  await act(() => Session.newTab(windowID));
  focusURL();
}

export function closeTab(item = view()?.window.selection) {
  if (!item) return act(() => System.closeWindow());
  return act(() => Session.close(windowID, item));
}

export const send = (item = view()?.editor?.item) => item && act(() => Requests.send(item, false));
export const cancel = (item = view()?.editor?.item) => item && act(() => Requests.cancel(item));
export const save = (item = view()?.editor?.item) => item && act(() => Requests.save(item));

/** The collection and folder of the selected request: where New Folder and Export Collection apply. */
export function folderTarget(): { collection: string; parent: string | null } | undefined {
  const v = view();
  const item = v?.window.selection;
  const collection = collectionOf(v?.collections ?? [], item?.collection);
  if (!item || !collection) return undefined;
  const parent = parentOf(collection.tree, item.request);
  return parent === undefined ? undefined : { collection: collection.id, parent };
}

export function newFolder(collection: string, parent: string | null) {
  askText({
    title: "New Folder",
    label: "Name",
    initial: "New Folder",
    action: "Create",
    onSubmit: (name) => act(() => Library.createFolder(collection, name, parent)),
  });
}

export async function openCollection() {
  await act(() => Library.open(windowID));
}

export async function importFromFile() {
  const source = await act(() => Interchange.chooseSource());
  if (source) openDialog({ kind: "import", source, collection: folderTarget()?.collection });
}

export async function importFromClipboard() {
  const source = await act(() => Interchange.clipboardSource());
  if (source === undefined) return;
  if (!source) return act(() => Session.alert("The clipboard has no text to import."));
  openDialog({ kind: "import", source, collection: folderTarget()?.collection });
}

export function open(item: Item, preview: boolean) {
  return act(() => Session.open(windowID, item, preview));
}

export function handleMenuCommand(command: string) {
  // A dialog in the page takes the window's commands, as a sheet does.
  if (useUI.getState().dialogs.length || view()?.editor?.saveSheet) return;
  const target = folderTarget();
  switch (command) {
    case "newRequest":
    case "newTab":
      return newRequest();
    case "newFolder":
      return target && newFolder(target.collection, target.parent);
    case "openCollection":
      return openCollection();
    case "closeTab":
      return closeTab();
    case "reopenTab":
      return act(() => Session.reopen(windowID));
    case "save":
      return save();
    case "exportCollection":
      return target && openDialog({ kind: "export", collection: target.collection, scope: { kind: "collection", id: zeroID } });
    case "import":
      return importFromFile();
    case "importClipboard":
      return importFromClipboard();
    case "variables":
      return openDialog({ kind: "variables" });
    case "toggleSidebar":
      return toggleSidebar();
    case "nextTab":
      return act(() => Session.selectAdjacent(windowID, 1));
    case "previousTab":
      return act(() => Session.selectAdjacent(windowID, -1));
    case "send":
      return view()?.editor?.canSend ? send() : undefined;
    case "cancel":
      return view()?.editor?.running ? cancel() : undefined;
    case "copyCommand":
      return view()?.editor && openDialog({ kind: "snippet" });
  }
}
