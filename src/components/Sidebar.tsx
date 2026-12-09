import { useEffect, useMemo, useRef, useState } from "react";
import { Library, Session, System, type CollectionView, type Item, type MenuEntry, type NodeView } from "../mygo";
import { importFromClipboard, importFromFile, newFolder, newRequest, open, openCollection } from "../lib/commands";
import { methodColor } from "../lib/methods";
import { fileManager, trashName } from "../lib/platform";
import { act, itemKey, sameItem, useStore, windowID } from "../lib/store";
import { findNode, parentOf } from "../lib/tree";
import { askText, openDialog, useUI } from "../lib/ui";
import { Icon } from "./Icon";

// The collections, their folders and requests, and the scratch requests: one tree, flat in the DOM with
// aria-level, so the arrow keys walk it the way it is drawn.

type Row =
  | { kind: "section"; key: string; label: string; expanded: boolean }
  | { kind: "collection"; key: string; collection: CollectionView; expanded: boolean }
  | { kind: "folder"; key: string; depth: number; collection: CollectionView; node: NodeView; expanded: boolean }
  | { kind: "request"; key: string; depth: number; item: Item; name: string; method: string; edited: boolean; restricted?: boolean; collection?: CollectionView; node?: NodeView }
  | { kind: "note"; key: string; depth: number; text: string; detail?: string; action?: { label: string; run: () => void } };

const dragType = "application/x-tavo-node";

function useExpansion() {
  const [collapsed, setCollapsed] = useState<Set<string>>(new Set());
  const [expanded, setExpanded] = useState<Set<string>>(new Set());
  return {
    collectionOpen: (id: string) => !collapsed.has(id),
    folderOpen: (id: string) => expanded.has(id),
    setCollection(id: string, open: boolean) {
      setCollapsed((s) => {
        const next = new Set(s);
        if (open) next.delete(id);
        else next.add(id);
        return next;
      });
    },
    setFolder(id: string, open: boolean) {
      setExpanded((s) => {
        const next = new Set(s);
        if (open) next.add(id);
        else next.delete(id);
        return next;
      });
    },
  };
}

/** Kept mounted while hidden, so its expanded folders come back with it. */
export function Sidebar({ hidden }: { hidden?: boolean }) {
  const view = useStore((s) => s.view);
  const selection = view?.window.selection;
  const expansion = useExpansion();
  const treeRef = useRef<HTMLDivElement>(null);
  const [focused, setFocused] = useState<string | null>(null);
  const [dropTarget, setDropTarget] = useState<string | null>(null);
  const focusSidebar = useUI((s) => s.focusSidebar);

  // Keep the selected request's folders open, so it is visible in the tree.
  const selectedKey = selection ? itemKey(selection) : null;
  useEffect(() => {
    if (!selection?.collection || !view) return;
    const collection = view.collections.find((c) => c.id === selection.collection);
    const path = collection && pathTo(collection.tree, selection.request);
    path?.forEach((id) => expansion.setFolder(id, true));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [selectedKey]);

  const rows = useMemo<Row[]>(() => {
    if (!view) return [];
    const rows: Row[] = [];
    if (view.scratch.length > 0) {
      const expanded = expansion.collectionOpen("scratch");
      rows.push({ kind: "section", key: "scratch", label: "Scratch", expanded });
      if (expanded) {
        for (const r of view.scratch) rows.push({ kind: "request", key: itemKey(r.item), depth: 2, item: r.item, name: r.name, method: r.method, edited: r.edited });
      }
    }
    for (const collection of view.collections) {
      const expanded = expansion.collectionOpen(collection.id);
      rows.push({ kind: "collection", key: collection.id, collection, expanded });
      if (!expanded) continue;
      if (!collection.available) {
        rows.push({ kind: "note", key: `${collection.id}/problem`, depth: 2, text: collection.problem ?? "Not available", detail: collection.path });
        continue;
      }
      if (collection.tree.length === 0 && collection.issues.length === 0) {
        rows.push({ kind: "note", key: `${collection.id}/empty`, depth: 2, text: "No requests yet.", action: { label: "Add Request", run: () => void act(() => Library.createRequest(windowID, collection.id, null)) } });
      }
      const walk = (nodes: NodeView[], depth: number) => {
        for (const node of nodes) {
          if (node.folder) {
            const open = expansion.folderOpen(node.id);
            rows.push({ kind: "folder", key: `${collection.id}/${node.id}`, depth, collection, node, expanded: open });
            if (open) walk(node.children ?? [], depth + 1);
          } else {
            const item = { collection: collection.id, request: node.id };
            rows.push({ kind: "request", key: itemKey(item), depth, item, name: node.name, method: node.method ?? "", edited: !!node.edited, restricted: node.restricted, collection, node });
          }
        }
      };
      walk(collection.tree, 2);
      if (collection.issues.length > 0) {
        const n = collection.issues.length;
        rows.push({
          kind: "note",
          key: `${collection.id}/issues`,
          depth: 2,
          text: `${n} file${n === 1 ? "" : "s"} need${n === 1 ? "s" : ""} attention`,
          detail: collection.issues.map((i) => `${i.path}: ${i.message}`).join("\n"),
        });
      }
    }
    return rows;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [view, expansion.collectionOpen, expansion.folderOpen]);

  // One row takes Tab: the focused one, else the selected request, else the first.
  const tabStop = rows.find((r) => r.key === focused)?.key ?? rows.find((r) => r.key === selectedKey)?.key ?? rows[0]?.key;

  const focusRow = (key: string | undefined) => {
    if (!key) return;
    setFocused(key);
    treeRef.current?.querySelector<HTMLElement>(`[data-key="${CSS.escape(key)}"]`)?.focus();
  };

  useEffect(() => {
    if (focusSidebar) focusRow(tabStop);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [focusSidebar]);

  function toggle(row: Row, open: boolean) {
    if (row.kind === "collection") expansion.setCollection(row.collection.id, open);
    else if (row.kind === "section") expansion.setCollection("scratch", open);
    else if (row.kind === "folder") expansion.setFolder(row.node.id, open);
  }

  function onKeyDown(event: React.KeyboardEvent, row: Row, index: number) {
    // Shortcuts with ⌘/Ctrl/Alt belong to the menus.
    if (event.altKey || ((event.metaKey || event.ctrlKey) && event.key !== "Backspace" && event.key !== "Delete")) return;
    const expandable = row.kind === "collection" || row.kind === "section" || row.kind === "folder";
    switch (event.key) {
      case "ArrowDown":
        focusRow(rows[Math.min(index + 1, rows.length - 1)]?.key);
        break;
      case "ArrowUp":
        focusRow(rows[Math.max(index - 1, 0)]?.key);
        break;
      case "Home":
        focusRow(rows[0]?.key);
        break;
      case "End":
        focusRow(rows.at(-1)?.key);
        break;
      case "ArrowRight":
        if (expandable && !row.expanded) toggle(row, true);
        else if (expandable) focusRow(rows[index + 1]?.key);
        else return;
        break;
      case "ArrowLeft": {
        if (expandable && row.expanded) {
          toggle(row, false);
          break;
        }
        // To the row's parent.
        const depth = "depth" in row ? row.depth : 1;
        for (let i = index - 1; i >= 0; i--) {
          const candidate = rows[i]!;
          if (("depth" in candidate ? candidate.depth : 1) < depth) {
            focusRow(candidate.key);
            break;
          }
        }
        break;
      }
      case "Enter":
      case " ":
        if (row.kind === "request") void open(row.item, event.key === " ");
        else if (expandable) toggle(row, !row.expanded);
        else if (row.kind === "note" && row.action) row.action.run();
        else return;
        break;
      case "F2":
        rename(row);
        break;
      case "Backspace":
      case "Delete":
        if (!(event.metaKey || event.ctrlKey) && event.key === "Backspace") return;
        void trash(row);
        break;
      case "ContextMenu":
        void menu(row);
        break;
      case "F10":
        if (!event.shiftKey) return;
        void menu(row);
        break;
      default:
        return;
    }
    event.preventDefault();
  }

  function rename(row: Row) {
    if (row.kind === "collection" && row.collection.available) {
      askText({ title: "Rename Collection", label: "Name", initial: row.collection.name, action: "Rename", onSubmit: (name) => act(() => Library.renameCollection(row.collection.id, name)) });
    } else if (row.kind === "folder") {
      askText({ title: "Rename Folder", label: "Name", initial: row.node.name, action: "Rename", onSubmit: (name) => act(() => Library.renameFolder(row.collection.id, row.node.id, name)) });
    } else if (row.kind === "request" && row.collection && row.node) {
      askText({ title: "Rename Request", label: "Name", initial: row.node.name, action: "Rename", onSubmit: (name) => act(() => Library.renameRequest(row.collection!.id, row.node!.id, name)) });
    }
  }

  async function trash(row: Row) {
    if (row.kind === "request" && !row.collection) return removeScratch(row);
    const target = row.kind === "folder" ? { collection: row.collection, node: row.node } : row.kind === "request" && row.collection && row.node ? { collection: row.collection, node: row.node } : null;
    if (!target) return;
    const unsaved = (await act(() => Library.unsavedIn(target.collection.id, target.node.id))) ?? 0;
    const button = await System.ask({
      message: `Move “${target.node.name}” to the ${trashName}?`,
      detail: (target.node.folder ? `The folder and everything in it move to the ${trashName}. ` : `The file moves to the ${trashName}. `)
        + (unsaved > 0 ? "Unsaved changes in its open requests will be lost." : `You can put it back from the ${trashName}.`),
      buttons: [`Move to ${trashName}`, "Cancel"],
      destructive: [0],
      cancel: 1,
    });
    if (button === 0) await act(() => Library.delete(target.collection.id, target.node.id));
  }

  async function removeScratch(row: Extract<Row, { kind: "request" }>) {
    if (row.edited) {
      const button = await System.ask({
        message: `Delete “${row.name}”?`,
        detail: "This scratch request and its unsaved changes will be lost in all windows.",
        buttons: ["Delete Request", "Cancel"],
        destructive: [0],
        cancel: 1,
      });
      if (button !== 0) return;
    }
    await act(() => Library.removeScratch(row.item));
  }

  async function removeCollection(collection: CollectionView) {
    if (collection.unsaved) {
      const button = await System.ask({
        message: `Remove “${collection.name}” from the sidebar?`,
        detail: "Some of its requests have unsaved changes, which will be lost. The folder on disk is not changed.",
        buttons: ["Discard Changes and Remove", "Cancel"],
        destructive: [0],
        cancel: 1,
      });
      if (button !== 0) return;
    }
    await act(() => Library.remove(collection.id));
  }

  async function menu(row: Row) {
    const entries: (MenuEntry & { run?: () => unknown })[] = [];
    const add = (label: string, run: () => unknown, disabled = false) => entries.push({ id: String(entries.length), label, run, disabled });
    const separator = () => entries.push({ id: String(entries.length), label: "", separator: true });
    if (row.kind === "collection") {
      const c = row.collection;
      add("New Request", () => (expansion.setCollection(c.id, true), act(() => Library.createRequest(windowID, c.id, null))), !c.available);
      add("New Folder…", () => (expansion.setCollection(c.id, true), newFolder(c.id, null)), !c.available);
      separator();
      add("Rename Collection…", () => rename(row), !c.available);
      add("Edit Variables…", () => openDialog({ kind: "variables", collection: c.id }), !c.available);
      separator();
      add(`Show in ${fileManager}`, () => act(() => System.reveal(c.path)));
      add("Remove from Sidebar", () => removeCollection(c));
    } else if (row.kind === "folder") {
      add("New Request", () => (expansion.setFolder(row.node.id, true), act(() => Library.createRequest(windowID, row.collection.id, row.node.id))));
      add("New Folder…", () => (expansion.setFolder(row.node.id, true), newFolder(row.collection.id, row.node.id)));
      separator();
      add("Rename…", () => rename(row));
      add("Duplicate", () => act(() => Library.duplicate(row.collection.id, row.node.id)));
      add("Move To…", () => openDialog({ kind: "moveTo", collection: row.collection.id, id: row.node.id }));
      separator();
      add(`Show in ${fileManager}`, () => act(() => System.reveal(row.node.path)));
      separator();
      add(`Move to ${trashName}…`, () => trash(row));
    } else if (row.kind === "request" && row.collection && row.node) {
      add("Open in New Tab", () => open(row.item, false));
      separator();
      add("Rename…", () => rename(row));
      add("Duplicate", () => act(() => Library.duplicate(row.collection!.id, row.node!.id)));
      add("Move To…", () => openDialog({ kind: "moveTo", collection: row.collection!.id, id: row.node!.id }));
      separator();
      add(`Show in ${fileManager}`, () => act(() => System.reveal(row.node!.path)));
      separator();
      add(`Move to ${trashName}…`, () => trash(row));
    } else if (row.kind === "request") {
      add("Delete Scratch Request…", () => removeScratch(row));
    } else {
      return;
    }
    const chosen = await act(() => System.contextMenu(entries.map(({ run: _run, ...entry }) => entry)));
    await entries.find((e) => e.id === chosen)?.run?.();
  }

  async function createMenu() {
    const entries: MenuEntry[] = [
      { id: "request", label: "New Request" },
      { id: "collection", label: "New Collection…" },
      { id: "", label: "", separator: true },
      { id: "import", label: "Import…" },
      { id: "clipboard", label: "Import from Clipboard" },
      { id: "open", label: "Open Collection…" },
    ];
    switch (await act(() => System.contextMenu(entries))) {
      case "request":
        return newRequest();
      case "collection":
        return openDialog({ kind: "newCollection" });
      case "import":
        return importFromFile();
      case "clipboard":
        return importFromClipboard();
      case "open":
        return openCollection();
    }
  }

  // Dragging moves a request or folder within its collection: onto a folder puts it inside, onto a
  // request puts it before that request, onto the collection puts it at the end of the top level.
  function drop(event: React.DragEvent, row: Row) {
    setDropTarget(null);
    const data = event.dataTransfer.getData(dragType);
    if (!data) return;
    event.preventDefault();
    const [collectionID, id] = data.split("/") as [string, string];
    const collection = row.kind === "collection" ? row.collection : "collection" in row ? row.collection : undefined;
    if (!collection) return;
    if (collection.id !== collectionID) {
      void act(() => Session.alert("Requests and folders can only be moved within their collection."));
      return;
    }
    const parent = row.kind === "folder" ? row.node.id : row.kind === "request" && row.node ? (parentOf(collection.tree, row.node.id) ?? null) : null;
    const before = row.kind === "request" ? row.node?.id : undefined;
    if (id === parent || id === before) return;
    const siblings = (parent ? findNode(collection.tree, parent)?.children ?? [] : collection.tree).filter((n) => n.id !== id);
    const index = before ? Math.max(siblings.findIndex((n) => n.id === before), 0) : siblings.length;
    void act(() => Library.move(collection.id, id, parent, index));
  }

  if (!view) return <aside className="sidebar" aria-label="Collections" />;

  return (
    <aside className="sidebar" aria-label="Collections" hidden={hidden}>
      <header className="sidebar-header">
        <h2>Collections</h2>
        <button type="button" className="icon-button" aria-label="Create or open" title="Create a request or collection, or open a collection" onClick={() => void createMenu()}>
          <Icon name="plus" />
        </button>
      </header>
      {rows.length === 0 ? (
        <div className="sidebar-empty">
          <p>No collections yet.</p>
          <p className="secondary">Open a collection folder, create one, or import from Postman, Insomnia, Bruno, OpenAPI or cURL.</p>
          <div className="sidebar-empty-actions">
            <button type="button" className="link-button" onClick={() => void openCollection()}>Open Collection…</button>
            <button type="button" className="link-button" onClick={() => openDialog({ kind: "newCollection" })}>New Collection…</button>
            <button type="button" className="link-button" onClick={() => void importFromFile()}>Import…</button>
          </div>
        </div>
      ) : (
        <div className="tree" role="tree" aria-label="Requests" ref={treeRef}>
          {rows.map((row, index) => {
            const depth = "depth" in row ? row.depth : 1;
            const common = {
              "data-key": row.key,
              tabIndex: row.key === tabStop ? 0 : -1,
              onFocus: () => setFocused(row.key),
              onKeyDown: (e: React.KeyboardEvent) => onKeyDown(e, row, index),
              onContextMenu: (e: React.MouseEvent) => (e.preventDefault(), void menu(row)),
              style: { "--depth": depth } as React.CSSProperties,
              "aria-level": depth,
            };
            const dropProps = row.kind === "collection" || row.kind === "folder" || (row.kind === "request" && row.collection)
              ? {
                  onDragOver: (e: React.DragEvent) => {
                    if (!e.dataTransfer.types.includes(dragType)) return;
                    e.preventDefault();
                    setDropTarget(row.key);
                  },
                  onDragLeave: () => setDropTarget((t) => (t === row.key ? null : t)),
                  onDrop: (e: React.DragEvent) => drop(e, row),
                }
              : {};
            const dropClass = dropTarget === row.key ? (row.kind === "request" ? " drop-before" : " drop-into") : "";
            switch (row.kind) {
              case "section":
                return (
                  <div key={row.key} {...common} role="treeitem" aria-expanded={row.expanded} aria-selected={false} className="tree-row tree-section" onClick={() => toggle(row, !row.expanded)}>
                    <Disclosure expanded={row.expanded} />
                    <span className="tree-label">{row.label}</span>
                  </div>
                );
              case "collection": {
                const c = row.collection;
                return (
                  <div key={row.key} {...common} {...dropProps} role="treeitem" aria-expanded={row.expanded} aria-selected={false} title={c.path}
                    className={`tree-row tree-collection${dropClass}`} onClick={() => toggle(row, !row.expanded)}>
                    <Disclosure expanded={row.expanded} />
                    <span className="tree-label">{c.name}</span>
                    {!c.available && <span className="visually-hidden">, not available</span>}
                    {c.unsaved && <span className="edited-dot" role="img" aria-label="Unsaved changes" />}
                  </div>
                );
              }
              case "folder":
                return (
                  <div key={row.key} {...common} {...dropProps} role="treeitem" aria-expanded={row.expanded} aria-selected={false}
                    className={`tree-row${dropClass}`} draggable
                    onDragStart={(e) => e.dataTransfer.setData(dragType, `${row.collection.id}/${row.node.id}`)}
                    onClick={() => toggle(row, !row.expanded)}>
                    <Disclosure expanded={row.expanded} />
                    <Icon name="folder" className="tree-folder-icon" />
                    <span className="tree-label">{row.node.name}</span>
                  </div>
                );
              case "request": {
                const selected = sameItem(row.item, selection);
                return (
                  <div key={row.key} {...common} {...dropProps} role="treeitem" aria-selected={selected}
                    className={`tree-row tree-request${selected ? " selected" : ""}${dropClass}`}
                    draggable={!!row.collection}
                    onDragStart={(e) => row.node && row.collection && e.dataTransfer.setData(dragType, `${row.collection.id}/${row.node.id}`)}
                    onClick={() => void open(row.item, true)}
                    onDoubleClick={() => void act(() => Session.pin(windowID, row.item))}>
                    <span className="method" style={{ color: methodColor(row.method) }}>{row.method || "—"}</span>
                    <span className="tree-label">{row.name}</span>
                    {row.restricted && <span className="tree-badge" role="img" aria-label="Read-only"><Icon name="lock" /></span>}
                    {row.edited && <span className="edited-dot" role="img" aria-label="Unsaved changes" />}
                  </div>
                );
              }
              case "note":
                return (
                  <div key={row.key} {...common} role="treeitem" aria-selected={false} className="tree-row tree-note" title={row.detail}
                    onClick={() => row.action?.run()}>
                    {row.action ? <span className="tree-action"><Icon name="plus" />{row.action.label}</span> : <span className="tree-label">{row.text}</span>}
                    {row.detail && row.kind === "note" && !row.action && <span className="visually-hidden">: {row.detail}</span>}
                  </div>
                );
            }
          })}
        </div>
      )}
    </aside>
  );
}

function Disclosure({ expanded }: { expanded: boolean }) {
  return <Icon name="chevronRight" className={`disclosure${expanded ? " open" : ""}`} />;
}

function pathTo(nodes: NodeView[], id: string, trail: string[] = []): string[] | undefined {
  for (const node of nodes) {
    if (node.id === id) return trail;
    if (node.folder) {
      const found = pathTo(node.children ?? [], id, [...trail, node.id]);
      if (found) return found;
    }
  }
  return undefined;
}
