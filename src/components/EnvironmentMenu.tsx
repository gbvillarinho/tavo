import { Requests, System, Variables, type EditorView, type MenuEntry } from "../mygo";
import { shortcut } from "../lib/platform";
import { act, useStore, zeroID } from "../lib/store";
import { openDialog } from "../lib/ui";
import { Icon } from "./Icon";

/**
 * The title bar's trailing actions: the environment of the selected request's collection, chosen in a native
 * menu (in every window, as in the Swift toolbar), and Environments and Variables. A scratch request also
 * chooses there whose variables it uses.
 */
export function EnvironmentMenu({ editor }: { editor: EditorView | null }) {
  const collections = useStore((s) => s.view?.collections) ?? [];
  const collection = collections.find((c) => c.id === editor?.variableCollection);
  const scratch = !!editor && (!editor.item.collection || editor.item.collection === zeroID);
  const active = collection?.environments.find((e) => e.id === collection.activeEnvironment);
  const label = active?.name ?? (collection?.activeEnvironment ? "Missing Environment" : "No Environment");

  async function open() {
    if (!editor) return;
    const entries: MenuEntry[] = [];
    if (collection) {
      entries.push({ id: "env:", label: "No Environment", checked: !collection.activeEnvironment });
      for (const e of collection.environments) entries.push({ id: `env:${e.id}`, label: e.name, checked: e.id === collection.activeEnvironment });
      entries.push({ id: "-1", label: "", separator: true }, { id: "manage", label: "Manage Environments…" });
    }
    if (scratch) {
      if (entries.length) entries.push({ id: "-2", label: "", separator: true });
      entries.push({ id: "-3", label: "Use Variables From", disabled: true });
      entries.push({ id: "use:", label: "No Collection", checked: !editor.variableCollection });
      for (const c of collections.filter((c) => c.available)) entries.push({ id: `use:${c.id}`, label: c.name, checked: c.id === editor.variableCollection });
    }
    const choice = await act(() => System.contextMenu(entries));
    if (!choice) return;
    if (choice === "manage") openDialog({ kind: "variables", collection: collection?.id });
    else if (choice.startsWith("env:") && collection) await act(() => Variables.selectEnvironment(collection.id, choice.slice(4) || null));
    else if (choice.startsWith("use:")) await act(() => Requests.setVariableCollection(editor.item, choice.slice(4) || null));
  }

  return (
    <div className="titlebar-actions">
      <button type="button" className="environment-button" disabled={!editor} aria-label={`Environment: ${label}`}
        title="Environment for this collection, in every window" onClick={() => void open()}>
        <Icon name="layers" />
        <span>{label}</span>
        <Icon name="chevronDown" />
      </button>
      <button type="button" className="icon-button" aria-label="Environments and Variables"
        title={`Environments and Variables (${shortcut("Mod+Alt+0")})`}
        onClick={() => openDialog({ kind: "variables", collection: collection?.id })}>
        <Icon name="braces" />
      </button>
    </div>
  );
}
