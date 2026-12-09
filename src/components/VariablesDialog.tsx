import { useEffect, useId, useMemo, useRef, useState } from "react";
import { System, Variables, type BindingView, type CollectionView, type Scope, type VariableBinding } from "../mygo";
import { credentialStore, thisComputer, trashName } from "../lib/platform";
import { SaveQueue } from "../lib/saveQueue";
import { act, call, message, refresh, useStore, zeroID } from "../lib/store";
import { validName } from "../lib/editor/template";
import { askText, closeDialog, openDialog } from "../lib/ui";
import { Dialog } from "./Dialog";
import { Icon } from "./Icon";

/** A new binding id, spelled as Go writes ids (upper case), so it is recognized once saved. */
const newID = () => crypto.randomUUID().toUpperCase();
const nameRule = "Names start with a letter or _, then letters, digits, _, . or -.";
const sameScope = (a: Scope, b: Scope) => a.kind === b.kind && (a.environment ?? "") === (b.environment ?? "");

/** The rows of a scope as the latest view has them. */
function rowsOf(scope: Scope, collection?: CollectionView): BindingView[] {
  const view = useStore.getState().view;
  if (scope.kind === "global") return view?.globals ?? [];
  const current = view?.collections.find((c) => c.id === collection?.id);
  if (scope.kind === "collection") return current?.variables ?? [];
  return current?.environments.find((e) => e.id === scope.environment)?.variables ?? [];
}

/** The selected environment, else the first, else the collection's own variables. */
function defaultScope(collection?: CollectionView): Scope {
  if (!collection) return { kind: "global" };
  const active = collection.environments.find((e) => e.id === collection.activeEnvironment) ?? collection.environments[0];
  return active ? { kind: "environment", environment: active.id } : { kind: "collection" };
}

/** Variables of the global scope, a collection and its environments. Changes are saved as they are made. */
export function VariablesDialog({ collection: initial }: { collection?: string }) {
  const view = useStore((s) => s.view);
  const collections = (view?.collections ?? []).filter((c) => c.available);
  const editor = view?.editor;
  const [collectionID, setCollectionID] = useState(
    () => initial ?? collections.find((c) => c.id === editor?.variableCollection)?.id ?? collections[0]?.id ?? "");
  const collection = collections.find((c) => c.id === collectionID);
  const [scope, setScope] = useState<Scope>(() => defaultScope(collection));
  const [filter, setFilter] = useState("");
  const [finishing, setFinishing] = useState(false);
  const queue = useMemo(() => new SaveQueue(), []);
  const filterID = useId();

  const environments = collection?.environments ?? [];
  const environment = scope.kind === "environment" ? environments.find((e) => e.id === scope.environment) : undefined;
  // A deleted environment, or a collection without the scope chosen, falls back to the default.
  const shown = scope.kind === "global" || (scope.kind === "collection" && collection) || environment;
  useEffect(() => {
    if (!shown) setScope(defaultScope(collection));
  }, [shown, collection]);

  const scopes: { scope: Scope; title: string; count: number; selected?: boolean }[] = [
    ...environments.map((e) => ({ scope: { kind: "environment", environment: e.id }, title: e.name, count: e.variables.length, selected: e.id === collection?.activeEnvironment })),
    ...(collection ? [{ scope: { kind: "collection" }, title: "Collection Variables", count: collection.variables.length }] : []),
    { scope: { kind: "global" }, title: "Global", count: view?.globals.length ?? 0 },
  ];

  async function done() {
    setFinishing(true);
    const valid = queue.commitVisibleRows();
    const saved = await queue.waitForWrites();
    setFinishing(false);
    if (valid && saved && !useStore.getState().view?.variablePrompt) closeDialog();
  }

  function newEnvironment() {
    if (!collection) return;
    void (async () => {
      if (!queue.commitVisibleRows() || !(await queue.waitForWrites())) return;
      openDialog({ kind: "newEnvironment", collection: collection.id,
        onCreated: (id) => setScope({ kind: "environment", environment: id }) });
    })();
  }

  async function environmentActions(id: string) {
    if (!collection) return;
    const entry = environments.find((e) => e.id === id);
    if (!entry) return;
    const index = environments.indexOf(entry);
    const choice = await System.contextMenu([
      { id: "import", label: "Import Variables…" },
      { id: "confirm", label: "Confirm Before Sending", checked: entry.confirmBeforeSending },
      { id: "", label: "", separator: true },
      { id: "rename", label: "Rename…" },
      { id: "duplicate", label: "Duplicate" },
      { id: "duplicateSecrets", label: `Duplicate with Secret Values on ${thisComputer === "this Mac" ? "This Mac" : "This Computer"}` },
      { id: "up", label: "Move Up", disabled: index === 0 },
      { id: "down", label: "Move Down", disabled: index === environments.length - 1 },
      { id: "", label: "", separator: true },
      { id: "delete", label: "Delete…" },
    ]);
    const c = collection.id;
    switch (choice) {
      case "import":
        return openDialog({ kind: "importVariables", collection: c, environment: id });
      case "confirm":
        return act(() => Variables.updateEnvironment(c, id, entry.name, !entry.confirmBeforeSending));
      case "rename":
        return askText({
          title: "Rename Environment", label: "Name", initial: entry.name, action: "Rename",
          onSubmit: (name) => void act(() => Variables.updateEnvironment(c, id, name, entry.confirmBeforeSending)),
        });
      case "duplicate":
      case "duplicateSecrets":
        return act(() => Variables.duplicateEnvironment(c, id, choice === "duplicateSecrets"));
      case "up":
      case "down":
        return act(() => Variables.moveEnvironment(c, id, index + (choice === "up" ? -1 : 1)));
      case "delete": {
        const affected = (await act(() => Variables.affectedByDeleting(c, id))) ?? [];
        const button = await System.ask({
          message: `Delete “${entry.name}”?`,
          detail: `The file moves to the ${trashName}; its secret values stay in the ${credentialStore}, so restoring the file restores it completely.`
            + (affected.length ? ` These requests use variables only it defines and will need another environment: ${affected.join(", ")}.` : "")
            + " Other people get the deletion through Git like any other change.",
          buttons: [`Move to ${trashName}`, "Cancel"], destructive: [0], cancel: 1,
        });
        if (button === 0) await act(() => Variables.deleteEnvironment(c, id));
      }
    }
  }

  return (
    <Dialog title="Variables" className="variables-dialog" onSubmit={() => void done()} footer={
      <>
        <p className="dialog-note">Changes are saved as you make them.</p>
        <button type="submit" className="button primary" disabled={finishing}>Done</button>
      </>
    }>
      <div className="variables-top">
        {collections.length ? (
          <select className="select" aria-label="Collection" value={collectionID}
            onChange={(e) => {
              setCollectionID(e.target.value);
              setScope(defaultScope(collections.find((c) => c.id === e.target.value)));
            }}>
            {collections.map((c) => <option key={c.id} value={c.id}>{c.name}</option>)}
          </select>
        ) : (
          <p className="field-help">No collection is open. Global variables apply to every request on {thisComputer}.</p>
        )}
        <label className="visually-hidden" htmlFor={filterID}>Filter Variables</label>
        <input id={filterID} className="input variables-filter" type="search" placeholder="Filter Variables" value={filter}
          spellCheck={false} autoComplete="off" onChange={(e) => setFilter(e.target.value)}
          onKeyDown={(e) => e.key === "Enter" && e.preventDefault()} />
      </div>

      <div className="variables-body">
        <nav className="scope-list" aria-label="Scopes">
          {collection && <h3 className="scope-heading">Environments</h3>}
          {scopes.map((entry, index) => {
            const isFirstVariables = entry.scope.kind !== "environment" && (index === 0 || scopes[index - 1]!.scope.kind === "environment");
            return (
              <div key={`${entry.scope.kind}/${entry.scope.environment ?? ""}`}>
                {isFirstVariables && (
                  <>
                    {collection && !environments.length && (
                      <button type="button" className="scope-add" onClick={newEnvironment}><Icon name="plus" /> New Environment…</button>
                    )}
                    <h3 className="scope-heading">Variables</h3>
                  </>
                )}
                <button type="button" className="scope-row" aria-current={sameScope(entry.scope, scope) || undefined}
                  onClick={() => setScope(entry.scope)}
                  onContextMenu={entry.scope.environment ? (e) => (e.preventDefault(), void environmentActions(entry.scope.environment!)) : undefined}>
                  <span className="scope-title">{entry.title}</span>
                  {entry.selected && <span className="scope-selected" title="Selected for sending" aria-label="selected for sending" />}
                  <span className="scope-count">{entry.count}</span>
                </button>
              </div>
            );
          })}
          {collection && environments.length > 0 && (
            <button type="button" className="scope-add" onClick={newEnvironment}><Icon name="plus" /> New Environment…</button>
          )}
        </nav>

        {shown ? (
          <ScopeEditor key={`${collectionID}/${scope.kind}/${scope.environment ?? ""}`} scope={scope} collection={collection}
            filter={filter} queue={queue} onActions={environment ? () => void environmentActions(environment.id) : undefined} />
        ) : (
          <div className="empty-state"><p className="empty-title">Choose an environment</p><p>Or Collection Variables, or Global.</p></div>
        )}
      </div>
    </Dialog>
  );
}

export function NewEnvironmentDialog({ collection: collectionID, onCreated }: { collection: string; onCreated: (id: string) => void }) {
  const collection = useStore((s) => s.view?.collections.find((c) => c.id === collectionID));
  const [name, setName] = useState("");
  const [source, setSource] = useState("");
  const [problem, setProblem] = useState("");
  const [busy, setBusy] = useState(false);
  const id = useId();

  async function submit() {
    if (busy) return;
    if (!name.trim()) return setProblem("Enter a name.");
    setBusy(true);
    try {
      const created = await act(() => source
        ? Variables.createEnvironmentFrom(collectionID, source, name.trim())
        : Variables.createEnvironment(collectionID, name.trim()));
      if (!created) return;
      await refresh();
      onCreated(created);
      closeDialog();
    } finally {
      setBusy(false);
    }
  }

  return <Dialog title="New Environment" onSubmit={() => void submit()} onClose={() => { if (!busy) closeDialog(); }} footer={<>
    <button type="button" className="button" disabled={busy} onClick={closeDialog}>Cancel</button>
    <button type="submit" className="button primary" disabled={busy}>{busy ? "Creating…" : "Create"}</button>
  </>}>
    <div className="dialog-fields">
      <div className="field">
        <label className="field-label" htmlFor={`${id}-name`}>Name</label>
        <input id={`${id}-name`} className="input" value={name} data-autofocus spellCheck={false} autoComplete="off"
          aria-invalid={!!problem || undefined} aria-describedby={problem ? `${id}-problem` : undefined}
          onChange={(e) => { setName(e.target.value); setProblem(""); }} />
        {problem && <p id={`${id}-problem`} className="field-problem" role="alert">{problem}</p>}
      </div>
      {collection && collection.environments.length > 0 && <div className="field">
        <label className="field-label" htmlFor={`${id}-source`}>Based on</label>
        <select id={`${id}-source`} className="select" value={source} onChange={(e) => setSource(e.target.value)}>
          <option value="">Empty environment</option>
          {collection.environments.map((e) => <option key={e.id} value={e.id}>{e.name}</option>)}
        </select>
        {source && <p className="field-help">Shared values are copied. Secret values and local overrides are not copied.</p>}
      </div>}
    </div>
  </Dialog>;
}

function ScopeEditor({ scope, collection, filter, queue, onActions }: {
  scope: Scope;
  collection?: CollectionView;
  filter: string;
  queue: SaveQueue;
  onActions?: () => void;
}) {
  useStore((s) => s.view); // Rows follow every change.
  const rows = rowsOf(scope, collection);
  const environment = scope.kind === "environment" ? collection?.environments.find((e) => e.id === scope.environment) : undefined;
  const [blankID, setBlankID] = useState(() => newID());
  useEffect(() => {
    if (rows.some((r) => r.binding.id === blankID)) setBlankID(newID());
  }, [rows, blankID]);

  const needle = filter.trim().toLowerCase();
  const visible = needle ? rows.filter((r) => r.binding.name.toLowerCase().includes(needle)) : rows;
  const blank: BindingView = { binding: { id: blankID, name: "", value: "", secret: false, enabled: true, description: "" } };
  const firstWithName = (name: string) => rows.find((r) => r.binding.name === name)?.binding.id;

  const title = scope.kind === "global" ? "Global" : scope.kind === "collection" ? "Collection Variables" : environment?.name ?? "Environment";
  const subtitle = scope.kind === "global"
    ? `Sent from every collection, below its own values. Kept on ${thisComputer} only.`
    : scope.kind === "collection"
      ? `Sent with every environment of “${collection?.name ?? ""}”; an environment's value wins. Kept in the collection's files.`
      : (collection?.activeEnvironment === environment?.id
        ? "Selected for sending, so its values are sent."
        : `Sent when “${environment?.name ?? ""}” is selected.`) + " Kept in the collection's files.";

  return (
    <section className="scope-editor" aria-label={title}>
      <header className="scope-header">
        <div>
          <h3 className="scope-name">{title}</h3>
          <p className="scope-subtitle">{subtitle}</p>
          {environment?.restriction && <p className="scope-subtitle"><Icon name="lock" /> Read-only: {environment.restriction}</p>}
        </div>
        {onActions && (
          <button type="button" className="icon-button" aria-label={`Actions for ${title}`} title="Environment Actions" onClick={onActions}>
            <Icon name="more" />
          </button>
        )}
      </header>
      <div className="variable-columns" aria-hidden="true"><span />
        <span>Name</span><span>Value</span><span />
      </div>
      <div className="variable-rows">
        {/* The blank row keeps its key as it becomes a variable, so its fields keep focus; a new one follows. */}
        {[...visible, ...(needle || rows.some((r) => r.binding.id === blankID) ? [] : [blank])].map((row) => (
          <VariableRow key={row.binding.id} row={row} scope={scope} collection={collection} queue={queue}
            draft={row.binding.id === blankID}
            duplicate={!!row.binding.name && firstWithName(row.binding.name) !== row.binding.id} />
        ))}
        {needle && !visible.length && <p className="field-help">No variables match “{filter.trim()}”.</p>}
      </div>
    </section>
  );
}

function VariableRow({ row, scope, collection, queue, draft, duplicate }: {
  row: BindingView;
  scope: Scope;
  collection?: CollectionView;
  queue: SaveQueue;
  draft: boolean;
  duplicate: boolean;
}) {
  const { binding } = row;
  const [name, setName] = useState(binding.name);
  const [value, setValue] = useState(binding.value);
  const [detail, setDetail] = useState(binding.description);
  const [local, setLocal] = useState(row.override ?? "");
  const [secret, setSecret] = useState("");
  const [revealed, setRevealed] = useState<string | null>(null);
  const [details, setDetails] = useState(false);
  const [invalid, setInvalid] = useState(false);
  const saving = useRef<VariableBinding | null>(null);
  const ref = useRef<HTMLDivElement>(null);
  const label = name || "variable";
  const collectionID = collection?.id ?? zeroID;
  const id = useId();

  // Values from Go replace the fields unless the user is typing in this row.
  useEffect(() => {
    if (ref.current?.contains(document.activeElement)) return;
    setName(binding.name);
    setValue(binding.value);
    setDetail(binding.description);
    setLocal(row.override ?? "");
  }, [binding.name, binding.value, binding.description, row.override]);

  useEffect(() => {
    queue.register(binding.id, () => {
      if (draft && !name && !value && !detail && !secret) return true;
      if (!validName(name)) return (setInvalid(true), false);
      commit();
      commitLocal();
      commitSecret();
      return true;
    });
    return () => queue.unregister(binding.id);
  });

  function update(change: (b: VariableBinding) => VariableBinding) {
    const original = saving.current ?? (draft ? binding : rowsOf(scope, collection).find((r) => r.binding.id === binding.id)?.binding);
    if (!original) return;
    const updated = change({ ...original });
    if (!validName(updated.name) || JSON.stringify(updated) === JSON.stringify(original)) return;
    saving.current = updated;
    const settle = () => {
      if (saving.current === updated) saving.current = null;
    };
    queue.enqueue(async () => {
      await refresh();
      const latest = rowsOf(scope, collection).map((r) => ({ ...r.binding }));
      const current = latest.find((b) => b.id === updated.id);
      if (current) {
        for (const key of ["name", "value", "description", "enabled"] as const) {
          if (original[key] !== updated[key]) (current as Record<string, unknown>)[key] = updated[key];
        }
      } else if (draft) {
        latest.push(updated);
      } else {
        settle();
        return false;
      }
      const result = await call(() => Variables.save(scope, collectionID, latest)).catch((error) => {
        void System.ask({ message: "The variables could not be saved.", detail: message(error), buttons: ["OK"], destructive: [], cancel: 0 });
        return false;
      });
      settle();
      return result;
    }, settle);
  }

  function commit() {
    if (!validName(name)) return setInvalid(!!name);
    setInvalid(false);
    update((b) => ({ ...b, name, description: detail, value: b.secret ? b.value : value }));
  }

  function commitLocal() {
    if (!collection || (row.override ?? "") === local) return;
    void act(() => Variables.setOverride(collection.id, binding, local || null));
  }

  function commitSecret() {
    if (!secret) return;
    const typed = secret;
    setSecret("");
    setRevealed(null);
    void act(() => Variables.setSecretValue(scope, collectionID, binding.id, typed));
  }

  async function reveal() {
    if (revealed !== null) return setRevealed(null);
    try {
      const result = await call(() => Variables.reveal(scope.kind === "global", collectionID, binding.id));
      setRevealed(result.found ? result.value : `Not set on ${thisComputer}`);
    } catch (error) {
      setRevealed(`Could not read: ${message(error)}`);
    }
  }

  async function remove() {
    if (draft) return (setName(""), setValue(""), setInvalid(false));
    const button = await System.ask({
      message: `Delete “${binding.name}”?`, detail: `This also removes its value on ${thisComputer}.`,
      buttons: ["Delete Variable", "Cancel"], destructive: [0], cancel: 1,
    });
    if (button === 0) await act(() => Variables.delete(scope, collectionID, binding.id));
  }

  async function menu() {
    if (draft) return;
    const choice = await System.contextMenu([
      { id: "enabled", label: binding.enabled ? "Disable Variable" : "Enable Variable" },
      { id: "details", label: "Variable Details…" },
      { id: "secret", label: `Secret (${credentialStore})`, checked: binding.secret },
      { id: "", label: "", separator: true },
      { id: "delete", label: "Delete Variable" },
    ]);
    if (choice === "enabled") update((b) => ({ ...b, enabled: !b.enabled }));
    else if (choice === "details") setDetails(true);
    else if (choice === "delete") void remove();
    else if (choice === "secret" && !binding.secret) {
      void act(() => Variables.makeSecret(scope, collectionID, rowsOf(scope, collection).map((r) => r.binding), [binding.id]));
    } else if (choice === "secret") {
      const button = await System.ask({
        message: `Store “${binding.name}” as plain text?`,
        detail: scope.kind === "global"
          ? `The value moves from the ${credentialStore} to Tavo's local settings file on ${thisComputer}.`
          : `The value moves from the ${credentialStore} into the collection files, which are plain text and often shared through Git.`,
        buttons: ["Store as Plain Text", "Cancel"], destructive: [0], cancel: 1,
      });
      if (button === 0) await act(() => Variables.makePlain(scope, collectionID, binding.id));
    }
  }

  const onKey = (save: () => void) => (e: React.KeyboardEvent) => {
    if (e.key === "Enter") (e.preventDefault(), save());
  };
  const marker = row.marker;
  const problem = invalid ? nameRule : duplicate ? "Another variable here has this name; the first one is used." : "";

  return (
    <div ref={ref} className={`variable-row${binding.enabled ? "" : " disabled"}`} role="group"
      aria-label={draft ? "New variable" : `${binding.name}${binding.enabled ? "" : ", disabled"}`}
      onContextMenu={draft ? undefined : (e) => (e.preventDefault(), void menu())}
      onBlur={(e) => {
        // Leaving the row saves what was typed in it.
        if (!e.currentTarget.contains(e.relatedTarget as Node)) (commit(), commitLocal(), commitSecret());
      }}>
      <div className="variable-line">
        <span className={`usage-mark${marker?.inEffect ? " in-effect" : ""}${marker?.isProblem ? " problem" : ""}`}
          title={marker?.help} aria-label={marker?.help} role={marker ? "img" : undefined} aria-hidden={!marker || undefined}
          style={marker ? undefined : { visibility: "hidden" }} />
        <input className="cell-input code" value={name} placeholder="Name" spellCheck={false} autoComplete="off"
          aria-label={draft ? "New variable name" : "Variable name"} aria-invalid={invalid || undefined}
          aria-describedby={problem ? `${id}-problem` : undefined}
          onChange={(e) => (setName(e.target.value), invalid && setInvalid(!validName(e.target.value)))}
          onKeyDown={onKey(commit)} />
        {binding.secret ? (
          <input className="cell-input code" type="password" value={secret} spellCheck={false} autoComplete="off"
            placeholder={row.secretState === "stored" ? `Stored in ${credentialStore}` : `Not set on ${thisComputer}`}
            aria-label={`Secret value of ${label}`} title={row.secretState === "stored" ? "Type to replace the secret" : `Set the secret on ${thisComputer}`}
            onChange={(e) => setSecret(e.target.value)} onKeyDown={onKey(commitSecret)} />
        ) : (
          <input className="cell-input code" value={value} placeholder="Value" spellCheck={false} autoComplete="off"
            aria-label={draft ? "New variable value" : `Value of ${label}`}
            onChange={(e) => setValue(e.target.value)} onKeyDown={onKey(commit)} />
        )}
        <span className="row-controls">
          {binding.secret && (
            <button type="button" className="icon-button" aria-label={revealed === null ? `Reveal ${label}` : `Hide ${label}`}
              aria-pressed={revealed !== null} onClick={() => void reveal()}>
              <Icon name={revealed === null ? "eye" : "eyeOff"} />
            </button>
          )}
          <button type="button" className="icon-button" aria-label={`Actions for ${label}`} disabled={draft} onClick={() => void menu()}>
            <Icon name="more" />
          </button>
          <button type="button" className="icon-button" aria-label={draft ? "Clear new variable" : `Delete ${label}`} onClick={() => void remove()}>
            <Icon name="trash" />
          </button>
        </span>
      </div>
      {problem && <p id={`${id}-problem`} className={invalid ? "field-problem" : "field-warning"}>{problem}</p>}
      {row.override !== undefined && <p className="field-help">Using {thisComputer}'s value.</p>}
      {row.secretState === "unavailable" && <p className="field-problem">{row.secretProblem}</p>}
      {revealed !== null && <p className="revealed code">{revealed}</p>}
      {details && (
        <div className="variable-details">
          <label className="field-label" htmlFor={`${id}-detail`}>Description</label>
          <input id={`${id}-detail`} className="input" value={detail} autoFocus onChange={(e) => setDetail(e.target.value)} onKeyDown={onKey(commit)} />
          {scope.kind !== "global" && !binding.secret && collection && (
            <>
              <label className="field-label" htmlFor={`${id}-local`}>Value on {thisComputer} only</label>
              <input id={`${id}-local`} className="input code" value={local} spellCheck={false} autoComplete="off"
                onChange={(e) => setLocal(e.target.value)} onKeyDown={onKey(commitLocal)} />
              <p className="field-help">Overrides the shared value on {thisComputer}.</p>
            </>
          )}
          <button type="button" className="button" onClick={() => setDetails(false)}>Hide Details</button>
        </div>
      )}
    </div>
  );
}
