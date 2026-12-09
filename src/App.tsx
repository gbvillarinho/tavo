import { useCallback, useEffect, useMemo, useState } from "react";
import { events } from "./mygo";
import { handleMenuCommand, newRequest, openCollection } from "./lib/commands";
import type { TemplateContext } from "./lib/editor/template";
import { isMac, shortcut } from "./lib/platform";
import { askPending } from "./lib/prompts";
import { sameItem, start, useStore } from "./lib/store";
import { toggleSidebar, useUI } from "./lib/ui";
import { TextPrompt } from "./components/Dialog";
import { Icon, Logo } from "./components/Icon";
import { SaveRequestDialog } from "./components/SaveRequestDialog";
import { NewEnvironmentDialog, VariablesDialog } from "./components/VariablesDialog";
import { RequestEditor } from "./components/RequestEditor";
import { ResponsePane } from "./components/ResponsePane";
import { Sidebar } from "./components/Sidebar";
import { Split } from "./components/Split";
import { CreateVariableDialog } from "./components/CreateVariableDialog";
import { ImportVariablesDialog } from "./components/ImportVariablesDialog";
import { MoveToDialog, NewCollectionDialog } from "./components/CollectionDialogs";
import { ExportDialog, ImportDialog } from "./components/InterchangeDialogs";
import { SnippetDialog } from "./components/SnippetDialog";
import { EnvironmentMenu } from "./components/EnvironmentMenu";
import { ReferencePopover, type OpenReference } from "./components/ReferencePopover";
import { TabBar } from "./components/TabBar";

export function App() {
  const view = useStore((s) => s.view);
  const editor = view?.editor;
  const dialogs = useUI((s) => s.dialogs);
  const announcement = useUI((s) => s.announcement);
  const sidebar = useUI((s) => s.sidebar);

  useEffect(() => {
    const stopView = start();
    const stopMenu = events.menuCommand.on((command) => void handleMenuCommand(command));
    return () => (stopView(), stopMenu());
  }, []);

  useEffect(() => {
    if (view) askPending(view);
  }, [view]);

  useEffect(() => {
    document.title = editor ? `${editor.document.name} — Tavo` : "Tavo";
  }, [editor?.document.name, editor]);

  const [reference, setReference] = useState<OpenReference | null>(null);
  const item = editor?.item;
  const context = useMemo<TemplateContext>(
    () => ({
      tokens: editor?.tokens ?? {},
      names: editor?.completionNames ?? [],
      open: (name, anchor) => item && setReference({ item, name, anchor }),
    }),
    [editor?.tokens, editor?.completionNames, item],
  );
  const closeReference = useCallback(() => setReference(null), []);

  return (
    <div className={`app${sidebar ? "" : " sidebar-hidden"}`}>
      <Sidebar hidden={!sidebar} />
      <header className="titlebar">
        <button type="button" className="icon-button" aria-label={sidebar ? "Hide Sidebar" : "Show Sidebar"} aria-pressed={sidebar}
          title={`${sidebar ? "Hide" : "Show"} Sidebar (${shortcut(isMac ? "Ctrl+Mod+S" : "Ctrl+B")})`} onClick={toggleSidebar}>
          <Icon name="sidebar" />
        </button>
        <EnvironmentMenu editor={editor ?? null} />
      </header>
      <main className="main">
        <TabBar />
        {editor ? (
          <Split key={`${editor.item.collection ?? ""}/${editor.item.request}`}
            top={<RequestEditor editor={editor} context={context} />}
            bottom={<ResponsePane editor={editor} />} />
        ) : view ? (
          <Start canReopen={view.window.canReopen} />
        ) : null}
      </main>
      {reference && sameItem(reference.item, item) && <ReferencePopover open={reference} onClose={closeReference} />}
      {dialogs.map((dialog, index) =>
        dialog.kind === "text" ? <TextPrompt key={index} request={dialog.request} />
        : dialog.kind === "variables" ? <VariablesDialog key={index} collection={dialog.collection} />
        : dialog.kind === "newEnvironment" ? <NewEnvironmentDialog key={index} collection={dialog.collection} onCreated={dialog.onCreated} />
        : dialog.kind === "importVariables" ? <ImportVariablesDialog key={index} collection={dialog.collection} environment={dialog.environment} />
        : dialog.kind === "newCollection" ? <NewCollectionDialog key={index} />
        : dialog.kind === "moveTo" ? <MoveToDialog key={index} collection={dialog.collection} id={dialog.id} />
        : dialog.kind === "import" ? <ImportDialog key={index} source={dialog.source} collection={dialog.collection} />
        : dialog.kind === "export" ? <ExportDialog key={index} collection={dialog.collection} scope={dialog.scope} format={dialog.format} />
        : dialog.kind === "snippet" ? editor && <SnippetDialog key={index} item={editor.item} />
        : dialog.kind === "createVariable" ? <CreateVariableDialog key={index} value={dialog.value} replace={dialog.replace} />
        : null)}
      {editor?.saveSheet && <SaveRequestDialog key={`${editor.item.request}`} editor={editor} />}
      <div className="visually-hidden" role="status" aria-live="polite">{announcement}</div>
    </div>
  );
}

/** With no tab open: what to do next. */
function Start({ canReopen }: { canReopen: boolean }) {
  const actions = [
    { title: "New Request", keys: shortcut("Mod+N"), run: () => void newRequest() },
    { title: "Open Collection…", keys: shortcut("Mod+O"), run: () => void openCollection() },
    ...(canReopen ? [{ title: "Reopen Closed Tab", keys: shortcut("Mod+Shift+T"), run: () => handleMenuCommand("reopenTab") }] : []),
  ];
  return (
    <div className="start">
      <div className="start-content">
        <Logo size={44} />
        <h1>Start a request</h1>
        <p className="secondary">Create a request or open a collection to get started.</p>
        <ul className="start-actions">
          {actions.map((action) => (
            <li key={action.title}>
              <button type="button" onClick={action.run}>
                <span>{action.title}</span>
                <kbd aria-hidden="true">{action.keys}</kbd>
              </button>
            </li>
          ))}
        </ul>
      </div>
    </div>
  );
}
