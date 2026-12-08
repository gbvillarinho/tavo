import { useEffect, useId, useState } from "react";
import { Variables, type ImportRow, type Scope } from "../mygo";
import { thisComputer } from "../lib/platform";
import { act, call, refresh, useStore, zeroID } from "../lib/store";
import { closeDialog } from "../lib/ui";
import { Dialog } from "./Dialog";

const newEnvironment = "new";

/**
 * Import from a .env file or a flat JSON object: preview, choose which rows are secret, and decide every
 * name that already exists. Go parses, checks every name and merges; secrets go to the credential store.
 */
export function ImportVariablesDialog({ collection: collectionID, environment }: { collection: string; environment?: string }) {
  const collection = useStore((s) => s.view?.collections.find((c) => c.id === collectionID));
  const globals = useStore((s) => s.view?.globals) ?? [];
  const [text, setText] = useState("");
  const [rows, setRows] = useState<ImportRow[]>([]);
  const [problem, setProblem] = useState("");
  const [target, setTarget] = useState(environment ?? collection?.activeEnvironment ?? newEnvironment);
  const [environmentName, setEnvironmentName] = useState("Imported");
  const [busy, setBusy] = useState(false);
  const id = useId();

  // Parse as the text changes; a parse error says what is wrong with the text.
  useEffect(() => {
    let live = true;
    if (!text.trim()) return (setRows([]), setProblem(""));
    void call(() => Variables.parse(text)).then(
      (parsed) => live && (setRows(parsed), setProblem("")),
      (error: unknown) => live && (setRows([]), setProblem(error instanceof Error ? error.message : String(error))),
    );
    return () => void (live = false);
  }, [text]);

  const existing = target === newEnvironment ? []
    : target === "collection" ? collection?.variables ?? []
    : target === "global" ? globals
    : collection?.environments.find((e) => e.id === target)?.variables ?? [];
  const exists = (row: ImportRow) => existing.some((b) => b.binding.name === row.name);
  const undecided = rows.some((r) => r.include && exists(r) && !r.duplicate);
  const included = rows.filter((r) => r.include).length;

  function update(index: number, change: Partial<ImportRow>) {
    setRows((all) => all.map((row, i) => (i === index ? { ...row, ...change } : row)));
  }

  async function chooseFile() {
    const read = await act(() => Variables.chooseFile());
    if (read) setText(read);
  }

  async function submit() {
    if (!collection || !included || undecided) return;
    setBusy(true);
    try {
      let scope: Scope;
      if (target === newEnvironment) {
        const created = await act(() => Variables.createEnvironment(collection.id, environmentName.trim()));
        if (!created) return;
        await refresh();
        scope = { kind: "environment", environment: created };
      } else {
        scope = target === "collection" || target === "global" ? { kind: target } : { kind: "environment", environment: target };
      }
      if (await act(() => Variables.import(scope, target === "global" ? zeroID : collection.id, rows))) closeDialog();
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog title="Import Variables" className="import-variables-dialog" onSubmit={() => void submit()} footer={
      <>
        <button type="button" className="button" onClick={closeDialog}>Cancel</button>
        <button type="submit" className="button primary"
          disabled={busy || !included || undecided || (target === newEnvironment && !environmentName.trim())}>
          {included ? `Import ${included} ${included === 1 ? "Variable" : "Variables"}` : "Import"}
        </button>
      </>
    }>
      <div className="dialog-fields">
        <div className="field">
          <div className="field-row">
            <label className="field-label" htmlFor={`${id}-text`}>Paste .env or JSON text</label>
            <button type="button" className="link-button" onClick={() => void chooseFile()}>Choose File…</button>
          </div>
          <textarea id={`${id}-text`} className="input code import-text" value={text} rows={4} spellCheck={false} autoFocus
            placeholder="API_URL=https://example.test"
            aria-invalid={!!problem || undefined} aria-describedby={problem ? `${id}-problem` : undefined}
            onChange={(e) => setText(e.target.value)} />
          {problem && <p id={`${id}-problem`} className="field-problem" role="alert">{problem}</p>}
        </div>

        <div className="field">
          <label className="field-label" htmlFor={`${id}-target`}>Import into</label>
          <select id={`${id}-target`} className="select" value={target} onChange={(e) => setTarget(e.target.value)}>
            <option value={newEnvironment}>New environment</option>
            {collection?.environments.map((e) => <option key={e.id} value={e.id}>Environment “{e.name}”</option>)}
            <option value="collection">Collection “{collection?.name}”</option>
            <option value="global">Global ({thisComputer})</option>
          </select>
        </div>
        {target === newEnvironment && (
          <div className="field">
            <label className="field-label" htmlFor={`${id}-env`}>Environment name</label>
            <input id={`${id}-env`} className="input" value={environmentName} spellCheck={false} autoComplete="off"
              onChange={(e) => setEnvironmentName(e.target.value)} />
          </div>
        )}

        <div className="field">
          <span className="field-label">Variables</span>
          {rows.length === 0 ? (
            <p className="field-help">Nothing to import yet. Paste text above or choose a file.</p>
          ) : (
            <ul className="import-rows" aria-label="Variables to import">
              {rows.map((row, index) => (
                <li key={`${row.name}-${index}`} className="import-row">
                  <input type="checkbox" checked={row.include} aria-label={`Import ${row.name}`}
                    onChange={(e) => update(index, { include: e.target.checked })} />
                  <span className="code import-name">{row.name}</span>
                  <span className="code import-value">{row.secret ? "••••••••" : row.value}</span>
                  <label className="checkbox-row">
                    <input type="checkbox" checked={row.secret} onChange={(e) => update(index, { secret: e.target.checked })} />
                    <span>Secret</span>
                  </label>
                  {row.include && exists(row) ? (
                    <select className="select small" aria-label={`${row.name} already exists`} value={row.duplicate}
                      aria-invalid={!row.duplicate || undefined}
                      onChange={(e) => update(index, { duplicate: e.target.value })}>
                      <option value="">Already exists…</option>
                      <option value="replace">Replace</option>
                      <option value="keepExisting">Keep Existing</option>
                    </select>
                  ) : <span />}
                </li>
              ))}
            </ul>
          )}
          {undecided && <p className="field-help">Choose Replace or Keep Existing for each name that already exists.</p>}
        </div>
      </div>
    </Dialog>
  );
}
